-- Unified search picker: one fzf-lua window, alt-1..6 switch scope and keep the query.
-- The symbol scopes take the hierarchy picker's keys (<leader>ci): alt-s search depth (file / project /
-- dependencies / environment / all), alt-d dependencies searched at depth 3, alt-k symbol kinds shown.
local Deps = require("config.hierarchy.deps")

local M = {}

local SymbolKind = vim.lsp.protocol.SymbolKind

-- Default tier: structure + variables/constants whose parent is a file, class, struct or impl block.
local STRUCTURE = {
  Class = true, Constructor = true, Enum = true, EnumMember = true, Field = true, Function = true,
  Interface = true, Method = true, Module = true, Namespace = true, Package = true, Property = true,
  Struct = true, Trait = true, Object = true, TypeParameter = true,
}
local VALUES = { Variable = true, Constant = true }
local CONTAINERS = {
  File = true, Module = true, Namespace = true, Package = true, Class = true, Struct = true,
  Interface = true, Enum = true, Object = true,
}
M.scopes = {
  { key = "alt-1", name = "file" },
  { key = "alt-2", name = "file (all)" },
  { key = "alt-3", name = "workspace" },
  { key = "alt-4", name = "workspace (all)" },
  { key = "alt-5", name = "hierarchy" },
  { key = "alt-6", name = "grep" },
}

---@class scopes.Opts
---@field query? string prompt text
---@field hide? table<string, true> symbol kinds hidden with alt-k
---@field fuzzy? boolean workspace scope: fzf filters the results of one LSP query (ctrl-g)
---@field lsp_query? string workspace scope: the query sent to the server in fuzzy mode

local function by_enum(a, b) return (SymbolKind[a] or 99) < (SymbolKind[b] or 99) end

--- alt-k (also in <leader>ci): checklist of symbol kinds in SymbolKind order; unchecked kinds are hidden.
---@param kinds table<string, true> kinds to offer
---@param hide table<string, true> hidden kinds, updated in place
function M.pick_kinds(kinds, hide, done)
  local list = vim.tbl_keys(kinds)
  if #list == 0 then
    vim.notify("No symbol kinds to pick: the language server returned no symbols yet", vim.log.levels.WARN)
    return done()
  end
  table.sort(list, by_enum)
  Deps.checklist("Symbol kinds shown", vim.tbl_map(function(k) return { key = k, text = k, kind = k } end, list), hide, done)
end

--- Title part for hidden kinds: "−Variable −Field", or "−5 kinds" past three; nil when none are hidden.
function M.hidden_label(hide)
  local list = vim.tbl_keys(hide)
  if #list == 0 then return nil end
  if #list > 3 then return ("−%d kinds"):format(#list) end
  table.sort(list, by_enum)
  return "−" .. table.concat(list, " −")
end

-- Window title with the search state, like <leader>ci's. Keys are listed by <F1>, not on screen.
local function title(name, depth, hide)
  return " " .. table.concat({ name, "scope: " .. depth, M.hidden_label(hide or {}) }, "  ·  ") .. " "
end

local function last_query(o)
  return FzfLua.get_last_query() or (o and o.last_query) or ""
end

-- Action reopening scope `i` with the prompt text and the current options, `patch` applied on top.
local function reopen(i, opts, patch)
  return function(_, o)
    M.open(i, vim.tbl_extend("force", opts, { query = last_query(o) }, patch or {}))
  end
end

-- Tables with `desc`: fzf-lua's <F1> help shows the desc instead of a function address.
local function scope_actions(opts)
  local acts = {}
  for i, s in ipairs(M.scopes) do
    acts[s.key] = { fn = reopen(i, opts, { fuzzy = false }), desc = "Go: " .. s.name }
  end
  return acts
end

local function with_file_actions(acts)
  return vim.tbl_extend("force", {}, require("fzf-lua.config").globals.actions.files, acts)
end

-- Manifest, direct dependencies and saved depth settings of the current buffer's project (shared with <leader>ci).
local function project(bufnr)
  local client = vim.lsp.get_clients({ bufnr = bufnr, method = "workspace/symbol" })[1]
  local ft = vim.bo[bufnr].filetype
  local p = Deps.project(vim.treesitter.language.get_lang(ft) or ft, vim.api.nvim_buf_get_name(bufnr),
    client and client.root_dir or vim.fn.getcwd())
  p.settings = Deps.load(p.key)
  return p
end

-- Kinds each server has returned this session, offered by alt-k. LSP servers do not declare the kinds
-- they emit (only the client declares the kinds it accepts), so this is learnt from their answers.
local seen = {} ---@type table<string, table<string, true>>
local function see(client, kind)
  if not (client and kind) then return end
  seen[client.name] = seen[client.name] or {}
  seen[client.name][kind] = true
end

---@return lsp.DocumentSymbol[]|lsp.SymbolInformation[], vim.lsp.Client?
local function document_symbols(bufnr, uri)
  local params = { textDocument = { uri = uri or vim.uri_from_bufnr(bufnr) } }
  for _, client in ipairs(vim.lsp.get_clients({ bufnr = bufnr, method = "textDocument/documentSymbol" })) do
    local res = client:request_sync("textDocument/documentSymbol", params, 5000, bufnr)
    if res and res.result and #res.result > 0 then
      return res.result, client -- first server that answers; avoids duplicates when two servers report symbols
    end
  end
  return {}
end

-- Flatten a DocumentSymbol tree into {sym, parent_kind, depth}.
local function flatten(symbols, parent_kind, depth, out)
  out = out or {}
  for _, s in ipairs(symbols) do
    out[#out + 1] = { sym = s, parent = parent_kind, depth = depth }
    if s.children then flatten(s.children, SymbolKind[s.kind], depth + 1, out) end
  end
  return out
end

-- alt-k list: kinds the buffer's servers returned (this file's symbols included) plus the hidden ones.
local function kinds_of(bufnr, hide)
  local syms, client = document_symbols(bufnr)
  for _, item in ipairs(flatten(syms, nil, 0)) do see(client, SymbolKind[item.sym.kind]) end
  local kinds = vim.deepcopy(hide)
  for _, c in ipairs(vim.lsp.get_clients({ bufnr = bufnr })) do
    for k in pairs(seen[c.name] or {}) do kinds[k] = true end
  end
  return kinds
end

-- alt-s / alt-d / alt-k. Depth 1 is the file scope, depths 2..5 the workspace scope.
local function symbol_actions(current, opts, depth)
  local all = current == 2 or current == 4
  local acts = scope_actions(opts)
  acts["alt-k"] = {
    desc = "Pick symbol kinds",
    fn = function(_, o)
      local query, bufnr, hide = last_query(o), vim.api.nvim_get_current_buf(), vim.deepcopy(opts.hide)
      M.pick_kinds(kinds_of(bufnr, hide), hide, function()
        M.open(current, vim.tbl_extend("force", opts, { query = query, hide = hide }))
      end)
    end,
  }
  acts["alt-s"] = {
    desc = "Next search depth",
    fn = function(_, o)
      local next = depth % #Deps.SCOPES + 1
      if next > 1 then
        local p = project(vim.api.nvim_get_current_buf())
        p.settings.symbols = next
        Deps.save(p.key, p.settings)
      end
      local scope = next == 1 and (all and 2 or 1) or (all and 4 or 3)
      M.open(scope, vim.tbl_extend("force", opts, { query = last_query(o), fuzzy = false }))
    end,
  }
  acts["alt-d"] = {
    desc = "Pick dependencies",
    fn = function(_, o)
      local query, p = last_query(o), project(vim.api.nvim_get_current_buf())
      Deps.select(p, p.settings, function()
        Deps.save(p.key, p.settings)
        M.open(current, vim.tbl_extend("force", opts, { query = query }))
      end)
    end,
  }
  return acts
end

-- "path:line:col:text" entries work with fzf-lua's file actions and builtin previewer.
local function entry(uri, pos, text)
  local fname = vim.fn.fnamemodify(vim.uri_to_fname(uri), ":.")
  return ("%s:%d:%d:%s"):format(fname, pos.line + 1, pos.character + 1, text)
end

-- Kind column: icon and kind name in the kind's colour (the <leader>cs sidebar's), padded to `width`.
local function kind_cell(kind, width)
  local icons = LazyVim and LazyVim.config.icons.kinds or {}
  local ok, hl = pcall(require, "trouble.config.highlights")
  local text = (icons[kind] or "") .. kind .. (" "):rep(width - #kind)
  return (require("fzf-lua.utils").ansi_from_hl(ok and hl.colors["Icon" .. kind] or "Special", text))
end

local function widest(items)
  local w = 0
  for _, it in ipairs(items) do w = math.max(w, #it.kind) end
  return w
end

local function keep_default(kind, parent, ft)
  if ft == "lua" and kind == "Package" then return false end -- lua_ls reports control flow as Package
  if STRUCTURE[kind] then return true end
  return VALUES[kind] and (parent == nil or CONTAINERS[parent]) or false
end

-- Trouble filter for the <leader>cs sidebar: same default tier (no locals).
function M.trouble_filter(items)
  return vim.tbl_filter(function(item)
    local parent = item.parent and item.parent.item.kind or nil
    return keep_default(item.item.kind, parent, vim.bo[item.buf].filetype)
  end, items)
end

local function file_scope(all, opts, current)
  local bufnr = vim.api.nvim_get_current_buf()
  local ft = vim.bo[bufnr].filetype
  local uri = vim.uri_from_bufnr(bufnr)
  local kept = {}
  local syms, client = document_symbols(bufnr)
  for _, item in ipairs(flatten(syms, nil, 0)) do
    local s, kind = item.sym, SymbolKind[item.sym.kind] or "Unknown"
    see(client, kind)
    if (all or keep_default(kind, item.parent, ft)) and not opts.hide[kind] then
      kept[#kept + 1] = { s = s, kind = kind, depth = item.depth }
    end
  end
  local width = widest(kept)
  local entries = vim.tbl_map(function(k) -- kind column first, then the name indented by nesting
    local s = k.s
    local pos = (s.selectionRange or (s.location and s.location.range) or s.range).start
    return entry(s.location and s.location.uri or uri, pos,
      ("%s  %s%s"):format(kind_cell(k.kind, width), ("  "):rep(k.depth), s.name))
  end, kept)
  FzfLua.fzf_exec(entries, {
    prompt = (all and "File (all)" or "File") .. "> ",
    query = opts.query,
    headers = false, -- no key hints on screen (fzf-lua would list the file actions)
    winopts = { title = title(all and "Symbols (all)" or "Symbols", Deps.SCOPES[1], opts.hide) },
    previewer = "builtin",
    actions = with_file_actions(symbol_actions(current, opts, 1)),
    fzf_opts = { ["--delimiter"] = ":", ["--with-nth"] = "4..", ["--no-sort"] = true },
  })
end

-- rust-analyzer: `#` asks for every symbol kind (default: types only), `*` searches dependencies instead of the workspace.
local function server_queries(client, query, depth)
  if client.name ~= "rust-analyzer" and client.name ~= "rust_analyzer" then return { query } end
  return depth >= 3 and { query .. "#", query .. "#*" } or { query .. "#" }
end

-- vtsls leaves library symbols out unless told otherwise.
local function ts_libraries(bufnr, include)
  for _, c in ipairs(vim.lsp.get_clients({ bufnr = bufnr, name = "vtsls" })) do
    local excluded = vim.tbl_get(c.settings, "typescript", "workspaceSymbols", "excludeLibrarySymbols") ~= false
    if excluded == include then
      c.settings = vim.tbl_deep_extend("force", c.settings,
        { typescript = { workspaceSymbols = { excludeLibrarySymbols = not include } } })
      c:notify("workspace/didChangeConfiguration", { settings = c.settings })
    end
  end
end

-- Servers answer in their own order (rust-analyzer: by name): exact matches first, then prefix, substring, fuzzy.
local function match_rank(name, query)
  if name == query then return 0 end
  local n, q = name:lower(), query:lower()
  if n == q then return 1 end
  if vim.startswith(n, q) then return 2 end
  return n:find(q, 1, true) and 3 or 4
end

local function add_workspace_symbol(found, c, s, query, p, opts, all, vis, grey)
  local kind = SymbolKind[s.kind] or "Unknown"
  see(c, kind)
  local fname = vim.uri_to_fname(s.location.uri)
  local place = Deps.classify(fname, p)
  if (all or STRUCTURE[kind] or VALUES[kind]) and not opts.hide[kind] and Deps.visible(place, vis) then
    local pos = s.location.range and s.location.range.start or { line = 0, character = 0 }
    local where = place.tier <= 2 and vim.fn.fnamemodify(fname, ":.") or vim.fs.basename(fname)
    found[#found + 1] = { rank = match_rank(s.name, query), tier = place.tier, i = #found, kind = kind,
      line = function(width) -- kind column first, like the <leader>cs sidebar
        return entry(s.location.uri, pos, ("%s  %s%s  %s"):format(kind_cell(kind, width), s.name,
          (s.containerName or "") ~= "" and grey("  in " .. s.containerName) or "",
          grey(("%s  %s:%d"):format(Deps.label(place), where, pos.line + 1))))
      end }
  end
end

local function workspace_entries(found)
  table.sort(found, function(a, b) -- project before dependencies within the same match rank
    if a.rank ~= b.rank then return a.rank < b.rank end
    if a.tier ~= b.tier then return a.tier < b.tier end
    return a.i < b.i
  end)
  local width = widest(found)
  return vim.tbl_map(function(f) return f.line(width) end, found)
end

-- workspace/symbol from every attached server, kept by kind tier, alt-k kinds and search depth.
local function workspace_lines(bufnr, clients, query, p, opts, all)
  local vis = { scope = p.settings.symbols, excluded = p.settings.excluded }
  local grey = require("fzf-lua.utils").ansi_codes.grey
  local found = {}
  for _, c in ipairs(clients) do
    for _, q in ipairs(server_queries(c, query, vis.scope)) do
      local res = c:request_sync("workspace/symbol", { query = q }, 5000, bufnr)
      for _, s in ipairs(res and res.result or {}) do
        add_workspace_symbol(found, c, s, query, p, opts, all, vis, grey)
      end
    end
  end
  return workspace_entries(found)
end

--- Live queries must not block typing: dispatch every server query, then format once all answered.
local function workspace_lines_async(bufnr, clients, query, p, opts, all, done)
  local vis = { scope = p.settings.symbols, excluded = p.settings.excluded }
  local grey = require("fzf-lua.utils").ansi_codes.grey
  local found, pending, finished = {}, 0, false
  local function finish()
    if finished then return end
    finished = true
    done(workspace_entries(found))
  end
  local requests = {}
  for _, c in ipairs(clients) do
    for _, q in ipairs(server_queries(c, query, vis.scope)) do
      requests[#requests + 1] = function()
        local id = c:request("workspace/symbol", { query = q }, function(err, result)
          if not err then
            for _, s in ipairs(result or {}) do
              add_workspace_symbol(found, c, s, query, p, opts, all, vis, grey)
            end
          end
          pending = pending - 1
          if pending == 0 then finish() end
        end, bufnr)
        if not id then
          pending = pending - 1
          if pending == 0 then finish() end
        end
        return id
      end
    end
  end
  pending = #requests
  if pending == 0 then return finish() end
  vim.defer_fn(finish, 5000) -- a stuck server must not keep the picker empty forever
  for _, request in ipairs(requests) do
    local ok, id = pcall(request)
    if not ok or not id then
      pending = pending - 1
      if pending == 0 then finish() end
    end
  end
end

local function workspace_scope(all, opts, current)
  local bufnr = vim.api.nvim_get_current_buf()
  local clients = vim.lsp.get_clients({ bufnr = bufnr, method = "workspace/symbol" })
  if #clients == 0 then
    return vim.notify("No language server with workspace symbols attached", vim.log.levels.WARN)
  end
  local p = project(bufnr)
  local depth = p.settings.symbols
  Deps.warn_missing(depth, p)
  ts_libraries(bufnr, depth >= 3)
  local acts = symbol_actions(current, opts, depth)
  acts["ctrl-g"] = {
    desc = opts.fuzzy and "Live LSP query" or "Fuzzy filter",
    fn = function(_, o)
      local q = last_query(o)
      M.open(current, vim.tbl_extend("force", opts, opts.fuzzy
        and { fuzzy = false, query = q ~= "" and q or opts.lsp_query }
        or { fuzzy = true, lsp_query = q, query = "" }))
    end,
  }
  local name = all and "Workspace (all)" or "Workspace"
  local fzf = {
    query = opts.query,
    headers = false,
    winopts = { title = title(all and "Symbols (all)" or "Symbols", Deps.describe(depth, p, p.settings), opts.hide) },
    previewer = "builtin",
    actions = with_file_actions(acts),
    fzf_opts = { ["--delimiter"] = ":", ["--with-nth"] = "4.." },
  }
  local function lines(q) return workspace_lines(bufnr, clients, q, p, opts, all) end
  if opts.fuzzy then
    fzf.prompt = ("%s [%s]> "):format(name, opts.lsp_query or "")
    return FzfLua.fzf_exec(lines(opts.lsp_query or ""), fzf)
  end
  local cache = {}
  local function live_lines(q, done)
    if cache[q] then return done(cache[q]) end
    workspace_lines_async(bufnr, clients, q, p, opts, all, function(entries)
      if #entries > 0 then cache[q] = entries end
      done(entries)
    end)
  end
  local function live(cb, _, items)
    if type(cb) ~= "function" then return end -- fzf-lua probes with the item list first
    live_lines(items and items[1] or "", function(entries)
      for _, e in ipairs(entries) do cb(e) end
      cb(nil)
    end)
  end
  fzf.prompt = name .. "> "
  return FzfLua.fzf_live(live, fzf)
end

-- LSP location pickers (references, implementations) filtered by the same depths as the symbol search.
-- alt-1..5 switch scope, alt-s cycles and saves the depth, alt-d picks the direct dependencies.
local LOCATIONS = {
  references = { method = "textDocument/references", label = "References" },
  implementations = { method = "textDocument/implementation", label = "Implementations", unique_lines = true },
}

local function location_actions(kind, opts, p, state, show)
  local function open(o) return M.locations(kind, o) end
  local acts = {}
  for i, name in ipairs(Deps.SCOPES) do
    acts["alt-" .. i] = {
      desc = "Scope: " .. name,
      fn = function() show(i) end,
      reload = true,
    }
  end
  acts["alt-s"] = {
    desc = "Next search depth",
    fn = function()
      local next = state.depth % #Deps.SCOPES + 1
      p.settings.refs = next
      Deps.save(p.key, p.settings)
      show(next)
    end,
    reload = true,
  }
  acts["alt-d"] = {
    desc = "Pick dependencies",
    fn = function(_, o)
      local query = last_query(o)
      vim.schedule(function() -- let the fzf window close before opening the Snacks checklist
        Deps.select(p, p.settings, function()
          Deps.save(p.key, p.settings)
          open(vim.tbl_extend("force", opts, { query = query, depth = state.depth }))
        end)
      end)
    end,
  }
  return acts
end

-- Location or LocationLink response -> {uri, pos} in the server's position encoding.
local function raw_locations(result)
  if result and (result.uri or result.targetUri) then result = { result } end
  local out = {}
  for _, l in ipairs(result or {}) do
    local range = l.targetSelectionRange or l.targetRange or l.range
    local uri = l.targetUri or l.uri
    if uri and range then out[#out + 1] = { uri = uri, pos = range.start } end
  end
  return out
end

-- Dependency sources are not open in the workspace; ensure the client is attached before querying.
local function attach(fname, client)
  local buf = vim.fn.bufadd(fname)
  if not vim.api.nvim_buf_is_loaded(buf) then vim.fn.bufload(buf) end
  if vim.bo[buf].filetype == "" then vim.bo[buf].filetype = vim.filetype.match({ buf = buf }) or "" end
  if not vim.lsp.buf_is_attached(buf, client.id) then pcall(vim.lsp.buf_attach_client, buf, client.id) end
  return buf
end

--- LSP references or implementations for the symbol under the cursor, filtered by the saved scope.
--- Rust servers only return usages inside a dependency when the query starts in that dependency,
--- so query the definition too when it lives outside the project.
---@param kind {method: string, label: string}
---@param opts? {query?: string, depth?: integer}
function M.locations(kind, opts)
  opts = opts or {}
  require("fzf-lua") -- `gr` / `gI` are set by lspconfig, so fzf-lua may not be loaded yet
  local bufnr = vim.api.nvim_get_current_buf()
  local clients = vim.lsp.get_clients({ bufnr = bufnr, method = kind.method })
  if #clients == 0 then
    return vim.notify("No language server with " .. kind.label:lower() .. " attached", vim.log.levels.WARN)
  end
  local p = project(bufnr)
  local depth = opts.depth or p.settings.refs
  local current = vim.api.nvim_buf_get_name(bufnr)
  local cursor_line = vim.api.nvim_win_get_cursor(0)[1]
  local rust = vim.bo[bufnr].filetype == "rust"
  local seen, found = {}, {}
  local function add(result, encoding)
    for _, item in ipairs(vim.lsp.util.locations_to_items(result or {}, encoding)) do
      local key = kind.unique_lines and ("%s:%d"):format(item.filename, item.lnum)
        or ("%s:%d:%d"):format(item.filename, item.lnum, item.col)
      if not seen[key] and not (item.filename == current and item.lnum == cursor_line) then
        seen[key] = true
        found[#found + 1] = { item = item, place = Deps.classify(item.filename, p) }
      end
    end
  end
  for _, c in ipairs(clients) do
    local function request(method, params, timeout, target)
      local res = c:request_sync(method, params, timeout, target or bufnr)
      return res and res.result or {}
    end
    local params = vim.lsp.util.make_position_params(0, c.offset_encoding)
    if kind.method == "textDocument/references" then params.context = { includeDeclaration = true } end
    add(request(kind.method, params, 15000), c.offset_encoding)

    local def_params = { textDocument = params.textDocument, position = params.position }
    local defs = rust and raw_locations(request("textDocument/definition", def_params, 5000)) or {}
    for _, def in ipairs(defs) do
      local fname = vim.uri_to_fname(def.uri)
      if fname ~= current and Deps.classify(fname, p).tier >= 3 then
        local dbuf = attach(fname, c)
        local dparams = { textDocument = { uri = def.uri }, position = def.pos }
        if kind.method == "textDocument/references" then dparams.context = { includeDeclaration = true } end
        add(request(kind.method, dparams, 15000, dbuf), c.offset_encoding)
      end
    end
  end
  table.sort(found, function(a, b) -- project before dependencies, then file order
    if a.place.tier ~= b.place.tier then return a.place.tier < b.place.tier end
    local x, y = a.item, b.item
    if x.filename ~= y.filename then return x.filename < y.filename end
    if x.lnum ~= y.lnum then return x.lnum < y.lnum end
    return x.col < y.col
  end)
  local entries = {}
  for d = 1, #Deps.SCOPES do
    local list = {}
    for _, f in ipairs(found) do
      if Deps.visible(f.place, { scope = d, excluded = p.settings.excluded }) then
        local it = f.item
        list[#list + 1] = entry(vim.uri_from_fname(it.filename), { line = it.lnum - 1, character = it.col - 1 }, it.text or "")
      end
    end
    entries[d] = list
  end

  -- Scope switches rewrite this file and reload fzf in place: no window flash, no LSP re-query.
  local content = vim.fn.tempname()
  local state = { depth = depth }
  local function show(d)
    state.depth = d
    vim.fn.writefile(entries[d], content)
    local win = require("fzf-lua.utils").fzf_winobj()
    if win then win:update_main_title(title(kind.label, Deps.describe(d, p, p.settings))) end
  end
  vim.fn.writefile(entries[depth], content)
  local read_cmd = vim.fn.executable("cat") == 1 and "cat" or "type"
  FzfLua.fzf_exec(read_cmd .. " " .. vim.fn.shellescape(content), {
    prompt = kind.label .. "> ",
    query = opts.query,
    headers = false,
    winopts = {
      title = title(kind.label, Deps.describe(depth, p, p.settings)),
      on_close = function() pcall(vim.fn.delete, content) end,
    },
    previewer = "builtin",
    actions = with_file_actions(location_actions(kind, opts, p, state, show)),
  })
end

---@param opts? {query?: string, depth?: integer}
function M.references(opts) return M.locations(LOCATIONS.references, opts) end

---@param opts? {query?: string, depth?: integer}
function M.implementations(opts) return M.locations(LOCATIONS.implementations, opts) end

local function grep_scope(opts)
  FzfLua.live_grep({
    search = opts.query,
    cwd = LazyVim and LazyVim.root() or nil,
    headers = false,
    actions = scope_actions(opts),
  })
end

---@param scope integer index into M.scopes
---@param opts? scopes.Opts
function M.open(scope, opts)
  opts = vim.tbl_extend("force", { hide = {} }, opts or {})
  if scope == 1 or scope == 2 then return file_scope(scope == 2, opts, scope) end
  if scope == 3 or scope == 4 then return workspace_scope(scope == 4, opts, scope) end
  if scope == 5 then return require("config.hierarchy").open({ query = opts.query, hide = opts.hide }) end
  return grep_scope(opts)
end

return M
