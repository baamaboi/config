-- Snacks picker over the hierarchy model: a foldable tree (h/l like jless), searchable (/),
-- with a member-kind filter (alt-k) and a search depth (file / project / dependencies / environment / all).
local Deps = require("config.hierarchy.deps")

local M = {}

local function location(fname, row)
  return ("%s:%d"):format(vim.fs.basename(fname), row + 1)
end

local function title(state)
  local s = state.settings
  local hidden = require("config.scopes").hidden_label(state.hide)
  return ("Hierarchy: %s  ·  scope: %s%s"):format(state.model.root.name, Deps.describe(s.scope, state.model.proj, s),
    hidden and ("  ·  " .. hidden) or "")
end

-- Tree items: types sorted by depth then name, each with its members; subtypes listed flat at the end.
local function build(state, searching)
  local root = { root = true, text = "" }
  local items = {}
  local function push(item, parent, sort)
    item.parent, item.sort = parent, sort
    items[#items + 1] = item
    return item
  end
  local n = 0
  for _, t in ipairs(state.model.types) do
    if t.depth == 0 or Deps.visible(t.place, state.settings) then
      n = n + 1
      local key = ("%04d"):format(n)
      local members = vim.tbl_filter(function(m) return not state.hide[m.kind] end, t.members)
      local open = searching or not state.closed[t.id]
      local ti = push({
        text = t.name, node = "type", t = t, id = t.id, kind = t.kind,
        file = t.fname, pos = { t.row + 1, t.col }, open = open, has_children = #members > 0,
      }, root, key)
      if open then
        for i, m in ipairs(members) do
          push({ text = m.name, node = "member", m = m, kind = m.kind, file = m.fname, pos = { m.row + 1, m.col } },
            ti, key .. ("%04d"):format(i))
        end
      end
    end
  end
  local subs = state.model.subtypes
  if #subs > 0 then
    local key = ("%04d"):format(n + 1)
    local open = searching or not state.closed.subtypes
    local g = push({
      text = "subtypes", node = "group", id = "subtypes", kind = "Folder", open = open, has_children = true, count = #subs,
      file = state.model.root.fname, pos = { state.model.root.row + 1, state.model.root.col },
    }, root, key)
    if open then
      for i, s in ipairs(subs) do
        push({ text = s.name, node = "subtype", t = s, kind = s.kind, file = s.fname, pos = { s.row + 1, s.col } },
          g, key .. ("%04d"):format(i))
      end
    end
  end
  local last = {} -- tree guides: flag the last child of every parent
  for _, it in ipairs(items) do
    if last[it.parent] then last[it.parent].last = nil end
    it.last = true
    last[it.parent] = it
  end
  return items
end

local function format(item, picker)
  local ret = Snacks.picker.format.tree(item, picker)
  local kinds = picker.opts.icons.kinds
  if item.node == "type" or item.node == "group" then
    ret[#ret + 1] = { item.has_children and (item.open and " " or " ") or "  ", "SnacksPickerTree" }
  end
  local kind = kinds[item.kind] and item.kind or "Unknown"
  ret[#ret + 1] = { kinds[kind], "SnacksPickerIcon" .. kind }
  local right = {}
  if item.node == "type" then
    local t = item.t
    ret[#ret + 1] = { t.name, t.depth == 0 and "SnacksPickerBold" or "SnacksPickerFile" }
    if t.via then ret[#ret + 1] = { "  " .. t.via, "SnacksPickerSpecial" } end
    right = {
      { t.depth == 0 and "self" or ("depth " .. t.depth), "SnacksPickerLabel" },
      { "  " .. Deps.label(t.place) .. "  ", "SnacksPickerComment" },
      { location(t.fname, t.row), "SnacksPickerDir" },
    }
  elseif item.node == "member" then
    local m = item.m
    ret[#ret + 1] = { m.name, m.overridden_by and "SnacksPickerDimmed" or nil }
    if m.detail then ret[#ret + 1] = { "  " .. m.detail, "SnacksPickerComment" } end
    if m.via then ret[#ret + 1] = { "  " .. m.via, "SnacksPickerSpecial" } end
    if m.overridden_by then ret[#ret + 1] = { "  overridden by " .. m.overridden_by, "SnacksPickerDimmed" } end
    right = { { location(m.fname, m.row), "SnacksPickerDir" } }
  elseif item.node == "group" then
    ret[#ret + 1] = { ("Subtypes (%d)"):format(item.count), "SnacksPickerBold" }
  else
    ret[#ret + 1] = { item.t.name }
    right = { { "  " .. Deps.label(item.t.place) .. "  ", "SnacksPickerComment" }, { location(item.t.fname, item.t.row), "SnacksPickerDir" } }
  end
  if #right > 0 then
    ret[#ret + 1] = { col = 0, virt_text = right, virt_text_pos = "right_align", hl_mode = "combine" }
  end
  return ret
end

local function refresh(picker)
  picker.list:set_target()
  picker:find()
end

---@param opts? {query?: string, state?: table, hide?: table<string, true>}
function M.open(opts)
  opts = opts or {}
  local state = opts.state
  if not state then
    local model, err = require("config.hierarchy").collect(vim.api.nvim_get_current_win())
    if not model then
      vim.notify("Hierarchy: " .. err, vim.log.levels.WARN)
      return
    end
    state = { model = model, settings = Deps.load(model.proj.key), closed = {} }
    Deps.warn_missing(state.settings.scope, model.proj)
    for _, t in ipairs(model.types) do -- dependency / std types start folded
      if t.place.tier >= 3 then state.closed[t.id] = true end
    end
  end
  state.hide = opts.hide or state.hide or {} -- member kinds hidden with alt-k, shared with the symbol search

  local actions = {
    hier_expand = {
      desc = "Expand",
      action = function(picker, item)
        if item and item.has_children and not item.open then
          state.closed[item.id] = nil
          refresh(picker)
        else
          picker:action("list_down")
        end
      end,
    },
    hier_collapse = {
      desc = "Collapse / parent",
      action = function(picker, item)
        if not item then return end
        if item.has_children and item.open and not state.searching then
          state.closed[item.id] = true
          return refresh(picker)
        end
        for it, idx in picker:iter() do
          if it == item.parent then return picker.list:view(idx) end
        end
      end,
    },
    hier_expand_all = {
      desc = "Expand all",
      action = function(picker)
        state.closed = {}
        refresh(picker)
      end,
    },
    hier_collapse_all = {
      desc = "Collapse all",
      action = function(picker)
        for _, t in ipairs(state.model.types) do state.closed[t.id] = true end
        state.closed.subtypes = true
        refresh(picker)
      end,
    },
    hier_scope = {
      desc = "Next search depth",
      action = function(picker)
        state.settings.scope = state.settings.scope % #Deps.SCOPES + 1
        Deps.save(state.model.proj.key, state.settings)
        Deps.warn_missing(state.settings.scope, state.model.proj)
        picker.title = title(state)
        refresh(picker)
      end,
    },
    hier_deps = {
      desc = "Pick dependencies",
      action = function(picker)
        local query = picker.input:get()
        picker:close()
        Deps.select(state.model.proj, state.settings, function()
          Deps.save(state.model.proj.key, state.settings)
          M.open({ state = state, query = query })
        end)
      end,
    },
    hier_kinds = {
      desc = "Pick symbol kinds",
      action = function(picker)
        local query = picker.input:get()
        picker:close()
        local kinds = vim.deepcopy(state.hide) -- member kinds in this hierarchy, plus the hidden ones
        for _, t in ipairs(state.model.types) do
          for _, m in ipairs(t.members) do kinds[m.kind] = true end
        end
        require("config.scopes").pick_kinds(kinds, state.hide, function() M.open({ state = state, query = query }) end)
      end,
    },
  }
  local shared_keys = {
    ["<a-s>"] = { "hier_scope", mode = { "n", "i" } },
    ["<a-d>"] = { "hier_deps", mode = { "n", "i" } },
    ["<a-k>"] = { "hier_kinds", mode = { "n", "i" } },
  }
  -- alt-1..6 jump to the other unified-search scopes (alt-5 is this picker)
  for i, s in ipairs(require("config.scopes").scopes) do
    if i ~= 5 then
      local name = "unified_" .. i
      actions[name] = {
        desc = "Go: " .. s.name:gsub("workspace", "wksp"), -- `?` help cuts descs at 17 chars
        action = function(picker)
          local o = { query = picker.input:get(), hide = state.hide }
          picker:close()
          vim.schedule(function() require("config.scopes").open(i, o) end)
        end,
      }
      shared_keys["<a-" .. i .. ">"] = { name, mode = { "n", "i" } }
    end
  end
  local list_keys = vim.tbl_extend("force", {
    -- table specs: Snacks shows the action desc in `?` help only for table key specs
    l = { "hier_expand" },
    h = { "hier_collapse" },
    ["<Right>"] = { "hier_expand" },
    ["<Left>"] = { "hier_collapse" },
    zR = { "hier_expand_all" },
    zM = { "hier_collapse_all" },
  }, shared_keys)

  Snacks.picker.pick({
    source = "hierarchy",
    title = title(state),
    pattern = opts.query,
    focus = "list", -- browse first (j/k/h/l), `/` to search
    finder = function(_, ctx)
      local searching = not ctx.filter:is_empty()
      ctx.picker.matcher.opts.keep_parents = searching -- show the type a matching member belongs to
      return build(state, searching)
    end,
    filter = {
      -- rebuild when switching between browsing (folds honoured) and searching (everything unfolded)
      transform = function(_, filter)
        local searching = not filter:is_empty()
        if state.searching ~= searching then
          state.searching = searching
          return true
        end
      end,
    },
    format = format,
    preview = "file",
    sort = { fields = { "sort" } },
    matcher = { sort_empty = false },
    actions = actions,
    win = { input = { keys = shared_keys }, list = { keys = list_keys } },
  })
end

return M
