-- Type hierarchy model: the type at the cursor, every supertype (with its members) and the direct subtypes.
-- Relationships come from the language server, members from treesitter (lang.lua), scopes from deps.lua.
--   python: LSP type hierarchy (pyrefly answers one level per call, so supertypes are walked in a loop)
--   rust:   implementations of the type + the traits they implement (incl. #[derive]) + supertraits
--   ts/js:  extends / implements clauses resolved with go-to-definition; subtypes via implementations
local Lang = require("config.hierarchy.lang")
local Deps = require("config.hierarchy.deps")

local M = {}

local TIMEOUT = 5000

---@class hier.Member
---@field name string
---@field kind string LSP symbol kind name (icon)
---@field cat "method"|"property"
---@field detail? string
---@field fname string
---@field row integer
---@field col integer
---@field via? string rust: the impl block that provides it
---@field overridden_by? string

---@class hier.Type
---@field id string
---@field name string
---@field kind string
---@field trait? boolean
---@field fname string
---@field row integer
---@field col integer
---@field depth integer 0 = the type at the cursor
---@field members hier.Member[]
---@field via? string
---@field place hier.Place

local function locations(res)
  if not res then return {} end
  if res.uri or res.targetUri then return { res } end
  return res
end

local function location_of(l)
  return vim.uri_to_fname(l.targetUri or l.uri), (l.targetSelectionRange or l.range).start
end

local C = {}
C.__index = C

local function collector(win)
  local bufnr = vim.api.nvim_win_get_buf(win)
  local best, score = nil, -1
  for _, client in ipairs(vim.lsp.get_clients({ bufnr = bufnr, method = "textDocument/definition" })) do
    local s = (client:supports_method("textDocument/prepareTypeHierarchy") and 2 or 0)
      + (client:supports_method("textDocument/implementation") and 1 or 0)
    if s > score then best, score = client, s end
  end
  return setmetatable({
    win = win, bufnr = bufnr, fname = vim.api.nvim_buf_get_name(bufnr), client = best,
    files = {}, types = {}, by_id = {}, subtypes = {}, sub_ids = {},
  }, C)
end

function C:request(method, params)
  local res = self.client:request_sync(method, params, TIMEOUT, self.bufnr)
  return res and res.result or nil
end

function C:params(f, row, col)
  return { textDocument = { uri = vim.uri_from_fname(f.fname) }, position = Lang.lsp_pos(f, row, col) }
end

-- vtsls (and pyright-style servers) only answer for documents they have open.
function C:ensure_open(fname)
  local buf = vim.fn.bufadd(fname)
  if not vim.api.nvim_buf_is_loaded(buf) then vim.fn.bufload(buf) end
  if vim.bo[buf].filetype == "" then vim.bo[buf].filetype = vim.filetype.match({ buf = buf }) or "" end
  if not vim.lsp.buf_is_attached(buf, self.client.id) then vim.lsp.buf_attach_client(buf, self.client.id) end
end

--- Type whose *name* go-to-definition at (row, col) of `f` lands on (used for the cursor).
function C:definition_type(f, row, col)
  local l = locations(self:request("textDocument/definition", self:params(f, row, col)))[1]
  if not l then return nil end
  local fname, pos = location_of(l)
  local df = Lang.parse(fname, self.files)
  if not df then return nil end
  local drow, dcol = pos.line, Lang.byte_col(df, pos)
  local node = Lang.type_at(df, drow, dcol)
  if node and Lang.on_name(node, drow, dcol) then return df, node end
end

function C:register(t)
  if self.by_id[t.id] then return self.by_id[t.id], false end
  self.types[#self.types + 1] = t
  self.by_id[t.id] = t
  return t, true
end

function C:add_type(f, node, depth, via)
  local t = Lang.type_info(f, node)
  t.id = t.fname .. ":" .. t.row
  if self.by_id[t.id] then return self.by_id[t.id], false end
  t.depth, t.via = depth, via
  t.members = Lang.members(f, node)
  return self:register(t)
end

local function contains(range, pos)
  local s, e = range.start, range["end"]
  return (pos.line > s.line or (pos.line == s.line and pos.character >= s.character))
    and (pos.line < e.line or (pos.line == e.line and pos.character <= e.character))
end

local CONTAINER = { Class = true, Struct = true, Interface = true, Enum = true }

-- Fallback when treesitter cannot read the declaration (syntax newer than the grammar): the server's
-- document symbols for that file, by position or, for derives, by trait name. Bases are not followed.
function C:symbol_type(fname, pos, depth, via, name)
  local SymbolKind = vim.lsp.protocol.SymbolKind
  local symbols = self:request("textDocument/documentSymbol", { textDocument = { uri = vim.uri_from_fname(fname) } })
  local best
  local function walk(list)
    for _, s in ipairs(list or {}) do
      local kind = SymbolKind[s.kind]
      if s.range and CONTAINER[kind] and (contains(s.range, pos) or (name and s.name == name and kind == "Interface")) then
        best = s
      end
      walk(s.children)
    end
  end
  walk(symbols)
  if not best then return nil end
  local sel = best.selectionRange.start
  local t = { id = fname .. ":" .. sel.line, name = best.name, kind = SymbolKind[best.kind], fname = fname,
    row = sel.line, col = sel.character, depth = depth, via = via, members = {} }
  t.trait = t.kind == "Interface"
  for _, ch in ipairs(best.children or {}) do
    local kind = SymbolKind[ch.kind]
    t.members[#t.members + 1] = { name = ch.name, kind = kind,
      detail = ch.detail, fname = fname, row = ch.selectionRange.start.line, col = ch.selectionRange.start.character }
  end
  return self:register(t)
end

--- Add the type declared at an LSP location. Returns type, is_new, and the treesitter file/node when
--- treesitter could read it (needed to follow its own bases).
---@param opts? {trait_name?: string, name?: string, kind?: string}
function C:type_at_location(fname, pos, depth, via, opts)
  opts = opts or {}
  local f = Lang.parse(fname, self.files)
  if f then
    local row, col = pos.line, Lang.byte_col(f, pos)
    local node = Lang.type_at(f, row, col)
    if not node and opts.trait_name and f.lang == "rust" then -- #[derive(X)] lands on the macro next to the trait
      node = Lang.find_trait(f, opts.trait_name)
    end
    if node then
      local t, new = self:add_type(f, node, depth, via)
      return t, new, f, node
    end
  end
  local t, new = self:symbol_type(fname, pos, depth, via, opts.trait_name)
  if t then return t, new end
  if opts.name then -- known only by name (no parser, no symbols): listed without members
    return self:register({ id = fname .. ":" .. pos.line, name = opts.name, kind = opts.kind or "Class", fname = fname,
      row = pos.line, col = pos.character, depth = depth, via = via, members = {} })
  end
end

--- Add the type that go-to-definition at (row, col) of `f` lands on.
function C:type_from_definition(f, row, col, depth, via, opts)
  local l = locations(self:request("textDocument/definition", self:params(f, row, col)))[1]
  if not l then return nil end
  local fname, pos = location_of(l)
  return self:type_at_location(fname, pos, depth, via, opts)
end

function C:add_subtype(t)
  local id = t.fname .. ":" .. t.row
  if self.sub_ids[id] then return end
  self.sub_ids[id] = true
  t.id = "sub:" .. id
  self.subtypes[#self.subtypes + 1] = t
end

--- The type to show: a type name under the cursor wins (`Base` in `class Child(Base)`, a trait in an
--- impl header), otherwise the enclosing class/struct/trait (rust: the self type of the enclosing impl).
function C:resolve_root()
  local f = Lang.parse(self.fname, self.files)
  if not f then return nil, "no treesitter parser for this file" end
  local cursor = vim.api.nvim_win_get_cursor(self.win)
  local row, col = cursor[1] - 1, cursor[2]
  local tf, tnode = self:definition_type(f, row, col)
  if tnode then return tf, tnode end
  local enclosing = Lang.type_at(f, row, col)
  local impl = f.lang == "rust" and Lang.impl_at(f, row, col)
  if impl and (not enclosing or impl:byte_length() < enclosing:byte_length()) then
    local ty = impl:field("type")[1]
    local trow, tcol
    if ty then trow, tcol = Lang.name_pos(f, ty) end
    if trow then
      tf, tnode = self:definition_type(f, trow, tcol)
      if tnode then return tf, tnode end
    end
  end
  if enclosing then return f, enclosing end
  return nil, "no class / struct / trait / interface under the cursor"
end

--- Breadth-first walk over declared bases (python/ts superclasses, rust supertraits).
function C:walk_bases(queue)
  while #queue > 0 do
    local q = table.remove(queue, 1)
    if q.f.lang ~= "rust" and q.f.fname ~= self.fname then self:ensure_open(q.f.fname) end
    for _, pos in ipairs(Lang.bases(q.f, q.node)) do
      local _, new, tf, tnode = self:type_from_definition(q.f, pos.row, pos.col, q.depth + 1, nil, { name = pos.name })
      if new and tnode then queue[#queue + 1] = { f = tf, node = tnode, depth = q.depth + 1 } end
    end
  end
end

function C:walk_type_hierarchy(f, node)
  local info = Lang.type_info(f, node)
  local items = self:request("textDocument/prepareTypeHierarchy", self:params(f, info.row, info.col))
  local root_item = items and items[1]
  if not root_item then return false end
  self:add_type(f, node, 0)
  local function key(item) return item.uri .. ":" .. item.selectionRange.start.line end
  local queue, seen = { { item = root_item, depth = 0 } }, { [key(root_item)] = true }
  while #queue > 0 do -- one level per request
    local q = table.remove(queue, 1)
    for _, sup in ipairs(self:request("typeHierarchy/supertypes", { item = q.item }) or {}) do
      if not seen[key(sup)] then
        seen[key(sup)] = true
        self:type_at_location(vim.uri_to_fname(sup.uri), sup.selectionRange.start, q.depth + 1, nil,
          { name = sup.name, kind = vim.lsp.protocol.SymbolKind[sup.kind] })
        queue[#queue + 1] = { item = sup, depth = q.depth + 1 }
      end
    end
  end
  self:fix_depths()
  for _, sub in ipairs(self:request("typeHierarchy/subtypes", { item = root_item }) or {}) do
    local pos = sub.selectionRange.start
    self:add_subtype({ name = sub.name, kind = vim.lsp.protocol.SymbolKind[sub.kind] or "Class",
      fname = vim.uri_to_fname(sub.uri), row = pos.line, col = pos.character })
  end
  return true
end

-- pyrefly returns the whole MRO from one supertypes request, so depth comes from the declared bases:
-- breadth-first over `class X(A, B)` edges matched by name; classes without bases inherit from `object`.
function C:fix_depths()
  local by_name, edges = {}, {}
  for _, t in ipairs(self.types) do by_name[t.name] = by_name[t.name] or t end
  for _, t in ipairs(self.types) do
    local f = Lang.parse(t.fname, self.files)
    local node = f and Lang.type_at(f, t.row, t.col)
    local list = {}
    for _, b in ipairs(node and Lang.bases(f, node) or {}) do
      if by_name[b.name] and by_name[b.name] ~= t then list[#list + 1] = by_name[b.name] end
    end
    if #list == 0 and by_name.object and t.name ~= "object" then list[1] = by_name.object end
    edges[t] = list
    t.depth = nil
  end
  local root = self.types[1]
  root.depth = 0
  local queue, max = { root }, 0
  while #queue > 0 do
    local t = table.remove(queue, 1)
    for _, b in ipairs(edges[t]) do
      if not b.depth then
        b.depth = t.depth + 1
        max = math.max(max, b.depth)
        queue[#queue + 1] = b
      end
    end
  end
  for _, t in ipairs(self.types) do t.depth = t.depth or max + 1 end -- unreachable by name: deepest
end

function C:implementation_subtypes(root)
  local f = Lang.parse(root.fname, self.files)
  for _, l in ipairs(locations(self:request("textDocument/implementation", self:params(f, root.row, root.col)))) do
    local fname, pos = location_of(l)
    local lf = Lang.parse(fname, self.files)
    local node = lf and Lang.type_at(lf, pos.line, Lang.byte_col(lf, pos))
    if node then
      local t = Lang.type_info(lf, node)
      if t.fname ~= root.fname or t.row ~= root.row then self:add_subtype(t) end
    end
  end
end

function C:walk_rust(f, node)
  local root = self:add_type(f, node, 0)
  local impls = locations(self:request("textDocument/implementation", self:params(f, root.row, root.col)))
  local traits = {}
  if root.trait then
    traits[1] = { f = f, node = node, depth = 0 }
    for _, l in ipairs(impls) do -- implementors are the "subtypes" of a trait
      local fname, pos = location_of(l)
      local lf = Lang.parse(fname, self.files)
      local impl = lf and Lang.impl_at(lf, pos.line, Lang.byte_col(lf, pos))
      if impl then
        local ty = impl:field("type")[1]
        local row, col = impl:start()
        self:add_subtype({ name = ty and Lang.text(lf, ty) or "?", kind = "Struct", fname = fname, row = row, col = col })
      end
    end
  else
    for _, l in ipairs(impls) do
      local fname, pos = location_of(l)
      local lf = Lang.parse(fname, self.files)
      if lf then
        local brow, bcol = pos.line, Lang.byte_col(lf, pos)
        local impl = Lang.impl_at(lf, brow, bcol)
        local trow, tcol, tname, via
        if impl then
          local trait = impl:field("trait")[1]
          via = trait and ("impl " .. Lang.text(lf, trait)) or "impl"
          for _, m in ipairs(Lang.impl_members(lf, impl)) do
            m.via = via
            root.members[#root.members + 1] = m
          end
          if trait then trow, tcol, tname = Lang.name_pos(lf, trait) end
        else -- rust-analyzer points derived impls at the name inside #[derive(...)]
          local word = lf.root:named_descendant_for_range(brow, bcol, brow, bcol)
          local attr = word
          while attr and attr:type() ~= "attribute_item" do attr = attr:parent() end
          if word and word:type() == "identifier" and attr then
            trow, tcol, tname, via = brow, bcol, Lang.text(lf, word), "derive"
          end
        end
        if trow then
          local _, new, tf, tnode = self:type_from_definition(lf, trow, tcol, 1, via == "derive" and via or nil,
            { trait_name = tname, name = tname, kind = "Interface" })
          if new and tnode then traits[#traits + 1] = { f = tf, node = tnode, depth = 1 } end
        end
      end
    end
  end
  self:walk_bases(traits) -- supertraits
end

--- Hierarchy model for the cursor in `win`.
---@return {root: hier.Type, types: hier.Type[], subtypes: hier.Type[], key: string, direct: table<string,string>}?, string?
function M.collect(win)
  local c = collector(win)
  if not c.client then return nil, "no language server with go-to-definition attached" end
  local f, node = c:resolve_root()
  if not f then return nil, node end
  if f.lang == "rust" then
    c:walk_rust(f, node)
  elseif not (c.client:supports_method("textDocument/prepareTypeHierarchy") and c:walk_type_hierarchy(f, node)) then
    local root = c:add_type(f, node, 0)
    c:walk_bases({ { f = f, node = node, depth = 0 } })
    c:implementation_subtypes(root)
  end
  local root = c.types[1]
  for _, t in ipairs(c.types) do -- private / doc-hidden / unstable members of supertypes are not reachable
    if t ~= root then t.members = vim.tbl_filter(function(m) return not m.hidden end, t.members) end
  end

  -- members shadowed by a nearer type (python override, rust trait method implemented by the type)
  local nearest = {}
  for _, t in ipairs(c.types) do
    for _, m in ipairs(t.members) do
      if not nearest[m.name] or t.depth < nearest[m.name].depth then nearest[m.name] = t end
    end
  end
  local function by_name(a, b) return a.name:lower() < b.name:lower() end
  for _, t in ipairs(c.types) do
    for _, m in ipairs(t.members) do
      if nearest[m.name].depth < t.depth then m.overridden_by = nearest[m.name].name end
    end
    table.sort(t.members, by_name)
  end
  table.sort(c.types, function(a, b)
    if a.depth ~= b.depth then return a.depth < b.depth end
    return by_name(a, b)
  end)
  table.sort(c.subtypes, by_name)

  local proj = Deps.project(f.lang, root.fname, c.client.root_dir or vim.fn.getcwd())
  for _, t in ipairs(c.types) do t.place = Deps.classify(t.fname, proj) end
  for _, t in ipairs(c.subtypes) do t.place = Deps.classify(t.fname, proj) end
  return { root = root, types = c.types, subtypes = c.subtypes, proj = proj }
end

--- Picker (Snacks) over the model.
function M.open(opts)
  require("config.hierarchy.picker").open(opts)
end

-- Trouble sidebar source "hierarchy": same model, folds per type, scope from the saved project setting.
M.last_key = nil
M.trouble_source = {
  get = function(cb, ctx)
    local model = M.collect(ctx.main.win)
    if not model then return cb({}) end
    M.last_key = model.proj.key
    local settings = Deps.load(model.proj.key)
    Deps.warn_missing(settings.scope, model.proj)
    local Item = require("trouble.item")
    local items, order = {}, 0
    local function new(fname, row, col, label, kind)
      order = order + 1
      local it = Item.new({ source = "hierarchy", filename = fname, pos = { row + 1, col }, label = label,
        order = order, item = { kind = kind } })
      items[#items + 1] = it
      return it
    end
    for _, t in ipairs(model.types) do
      if t.depth == 0 or Deps.visible(t.place, settings) then
        local ti = new(t.fname, t.row, t.col, ("%s  [%s]"):format(t.name, t.depth == 0 and "self" or ("depth " .. t.depth)), t.kind)
        for _, m in ipairs(t.members) do
          ti:add_child(new(m.fname, m.row, m.col, m.name .. (m.overridden_by and ("  (overridden by " .. m.overridden_by .. ")") or ""), m.kind))
        end
      end
    end
    if #model.subtypes > 0 then
      local g = new(model.root.fname, model.root.row, model.root.col, ("Subtypes (%d)"):format(#model.subtypes), "Folder")
      for _, s in ipairs(model.subtypes) do g:add_child(new(s.fname, s.row, s.col, s.name, s.kind)) end
    end
    cb(items)
  end,
}

--- Sidebar `T`: cycle the saved search depth for the current project.
function M.cycle_scope()
  if not M.last_key then return end
  local s = Deps.load(M.last_key)
  s.scope = s.scope % #Deps.SCOPES + 1
  Deps.save(M.last_key, s)
  vim.notify("Hierarchy scope: " .. Deps.SCOPES[s.scope])
end

return M
