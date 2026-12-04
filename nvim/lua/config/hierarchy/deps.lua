-- Search depth for the hierarchy picker and the symbol search: which file a type lives in decides whether it is shown.
--   1 file · 2 project · 3 dependencies: the direct ones declared in the project config (alt-d picks them,
--   remembered per project) · 4 environment: every installed package the server resolves (the selected venv,
--   the project's node_modules, cargo's registry) · 5 all: adds the standard library and server-bundled libraries
local M = {}

M.SCOPES = { "file", "project", "dependencies", "environment", "all" }

local STORE = vim.fn.stdpath("data") .. "/hierarchy-scopes.json"
local MANIFEST = { -- Python has several package managers: PY_CONFIGS
  rust = "Cargo.toml",
  typescript = "package.json",
  tsx = "package.json",
  javascript = "package.json",
}

local function normalize(name)
  return (name:lower():gsub("[-_.]+", "-"))
end

local function read(path)
  local ok, lines = pcall(vim.fn.readfile, path)
  return ok and lines or nil
end

-- manifests ---------------------------------------------------------------------------------------

local function unquote(s)
  return (s:gsub("^['\"]+", ""):gsub("['\"]+$", ""))
end

---@param deps table<string, string> normalized -> display name
local function add(deps, name)
  name = name and unquote(vim.trim(name)) or ""
  if name ~= "" and name ~= "python" then deps[normalize(name)] = name end
end

-- Name in one Python requirement: "Django>=4", "requests[socks]", "pkg @ https://…", "git+https://…#egg=pkg".
local function req_name(spec)
  local egg = spec:match("#egg=([%w._%-]+)")
  if egg then return egg end
  local name, rest = spec:match("^%s*([%w][%w._%-]*)%s*(.*)$")
  if name and not rest:match("^[:/+\\]") then return name end -- not a URL, VCS URL or a path
end

-- style "python": pyproject.toml (PEP 621 / 735, uv, rye, poetry, pdm, hatch, pixi); "pipfile";
-- "cargo": the keys of *dependencies tables (Cargo.toml, pixi.toml).
local function toml_deps(path, style, deps)
  local lines = read(path)
  if not lines then return deps end
  local src = table.concat(lines, "\n")
  local ok, parser = pcall(vim.treesitter.get_string_parser, src, "toml")
  if not ok then return deps end
  local function text(n) return vim.treesitter.get_node_text(n, src) end
  for _, tbl in ipairs(parser:parse()[1]:root():named_children()) do
    if tbl:type() == "table" then
      local header = unquote(text(tbl:named_child(0)))
      for _, pair in ipairs(tbl:named_children()) do
        if pair:type() == "pair" then
          local key, value = unquote(text(pair:named_child(0))), pair:named_child(1)
          if style == "python" then
            if value and value:type() == "array" and ((header == "project" and key == "dependencies")
                  or header == "project.optional-dependencies" or header == "dependency-groups"
                  or header == "tool.pdm.dev-dependencies"
                  or ((header == "tool.uv" or header == "tool.rye") and key == "dev-dependencies")
                  or (header:match("^tool%.hatch%.envs%.[^.]+$") and key:match("dependencies$"))) then
              for _, s in ipairs(value:named_children()) do -- ["Django>=4", "requests[socks]"]
                if s:type() == "string" then add(deps, req_name(unquote(text(s)))) end
              end
            elseif (header:match("^tool%.poetry") or header:match("^tool%.pixi")) and header:match("dependencies$") then
              add(deps, key)
            end
          elseif style == "pipfile" then
            if header == "packages" or header == "dev-packages" then add(deps, key) end
          elseif header:match("dependencies$") then -- [dependencies], [dev-dependencies], [target.'x'.dependencies] ...
            local renamed = value and value:type() == "inline_table" and text(value):match("package%s*=%s*['\"]([^'\"]+)")
            add(deps, renamed or key)
          elseif header:match("dependencies%.[^.]+$") and key == "package" then
            add(deps, text(value))
          end
        end
      end
      local name = style == "cargo" and header:match("dependencies%.([^.]+)$") -- [dependencies.tokio]
      local renamed = name and text(tbl):match("package%s*=%s*['\"]")
      if name and not renamed then add(deps, name) end
    end
  end
  return deps
end

local function package_json_deps(path)
  local lines = read(path)
  local ok, json = pcall(vim.json.decode, lines and table.concat(lines, "\n") or "")
  local deps = {}
  if not ok or type(json) ~= "table" then return deps end
  for _, section in ipairs({ "dependencies", "devDependencies", "peerDependencies", "optionalDependencies" }) do
    for name in pairs(type(json[section]) == "table" and json[section] or {}) do
      deps[normalize(name)] = name
    end
  end
  return deps
end

-- pip / pip-tools / uv pip requirement files: one requirement per line, -r includes followed.
local function requirements_deps(path, deps, seen)
  seen = seen or {}
  if seen[path] then return end
  seen[path] = true
  for _, l in ipairs(read(path) or {}) do
    l = l:gsub("^%s*#.*", ""):gsub("%s+#.*", "") -- comments, but not git+https://…#egg=name
    local opt, arg = l:match("^%s*(%-%-?[%w-]+)[%s=]*(.-)%s*$")
    if opt == "-r" or opt == "--requirement" then
      requirements_deps(arg:match("^/") and arg or vim.fs.joinpath(vim.fs.dirname(path), arg), deps, seen)
    elseif opt == "-e" or opt == "--editable" then
      add(deps, req_name(arg))
    elseif not opt then -- other options (-c, --hash, -i …) name no dependency
      add(deps, req_name(l))
    end
  end
end

-- setuptools: [options] install_requires and [options.extras_require], one requirement per (indented) line.
local function setup_cfg_deps(path, deps)
  local section, collecting
  for _, l in ipairs(read(path) or {}) do
    if l:match("^%[") then
      section, collecting = l:match("^%[%s*(.-)%s*%]"), false
    elseif l:match("^[%w_]") then
      local key, value = l:match("^([%w_.%-]+)%s*[=:]%s*(.*)$")
      collecting = section == "options.extras_require" or (section == "options" and key == "install_requires")
      if collecting then add(deps, req_name(value or "")) end
    elseif collecting then
      add(deps, req_name(l))
    end
  end
end

-- setup.py: literal install_requires=[…] and extras_require={…: […]}.
local function setup_py_deps(path, deps)
  local src = table.concat(read(path) or {}, "\n")
  local lists = { src:match("install_requires%s*=%s*(%b[])") }
  for list in (src:match("extras_require%s*=%s*(%b{})") or ""):gmatch("%b[]") do lists[#lists + 1] = list end
  for _, list in ipairs(lists) do
    for _, s in list:gmatch("(['\"])(.-)%1") do add(deps, req_name(s)) end
  end
end

-- conda environment.yml: the dependencies list, its pip sub-list included.
local function conda_deps(path, deps)
  local inside = false
  for _, l in ipairs(read(path) or {}) do
    if l:match("^dependencies:") then
      inside = true
    elseif l:match("^[^%s#]") then
      inside = false
    elseif inside then
      local item = l:match("^%s*%-%s*(.+)$")
      if item then add(deps, req_name((item:gsub("^[%w_.%-]+::", "")))) end -- drop a channel:: prefix
    end
  end
end

-- Python configs in priority order, tried in each directory from the file up to the project root. The first that
-- declares a dependency wins, so a pyproject.toml with tool settings only falls through to requirements.txt.
local PY_CONFIGS = {
  { globs = { "pyproject.toml" }, parse = function(p, d) toml_deps(p, "python", d) end },
  { globs = { "pixi.toml" }, parse = function(p, d) toml_deps(p, "cargo", d) end },
  { globs = { "Pipfile" }, parse = function(p, d) toml_deps(p, "pipfile", d) end },
  { globs = { "*requirements*.in", "requirements/*.in" }, parse = requirements_deps }, -- pip-tools: direct deps only
  { globs = { "*requirements*.txt", "requirements/*.txt" }, parse = requirements_deps },
  { globs = { "setup.cfg" }, parse = setup_cfg_deps },
  { globs = { "setup.py" }, parse = setup_py_deps },
  { globs = { "environment.yml", "environment.yaml" }, parse = conda_deps },
}

local function python_config(fname, root)
  for dir in vim.fs.parents(fname) do
    for _, cfg in ipairs(PY_CONFIGS) do
      local paths, deps = {}, {}
      for _, g in ipairs(cfg.globs) do vim.list_extend(paths, vim.fn.glob(dir .. "/" .. g, false, true)) end
      table.sort(paths, function(a, b) return #a == #b and a < b or #a < #b end) -- requirements.txt first
      for _, p in ipairs(paths) do cfg.parse(p, deps) end
      if next(deps) then
        return { path = paths[1], name = paths[1]:sub(#dir + 2) .. (#paths > 1 and (" +" .. #paths - 1) or ""), deps = deps }
      end
    end
    if dir == root then break end
  end
  return { deps = {} }
end

-- Nearest dependency config of the file: path and display name are nil when none is found.
---@return {path: string?, name: string?, deps: table<string, string>}
local function manifest(lang, fname, root)
  if lang == "python" then return python_config(fname, root) end
  local name = MANIFEST[lang]
  local path = name and vim.fs.find(name, { upward = true, path = vim.fs.dirname(fname), type = "file" })[1]
  if not path then return { deps = {} } end
  return { path = path, name = name, deps = name == "package.json" and package_json_deps(path) or toml_deps(path, "cargo", {}) }
end

---@class hier.Project
---@field key string settings key: the config path, or the project root when there is none
---@field config? string config the direct dependencies come from ("pyproject.toml"); nil when none was found
---@field direct table<string, string> direct dependencies, normalized -> declared name
---@field lang string
---@field root_file string
---@field project string project root

--- Settings key, dependency config and the classify() context for a file of the project at `root`.
---@return hier.Project
function M.project(lang, fname, root)
  local m = manifest(lang, fname, root)
  return { key = m.path or root, config = m.name, direct = m.deps, lang = lang, root_file = fname, project = root }
end

-- which dependency a file belongs to ---------------------------------------------------------------

local py_tops = {} ---@type table<string, table<string, string>> site-packages dir -> top-level module -> dist

-- Import name -> distribution name (yaml -> pyyaml, rest_framework -> djangorestframework).
local function python_dist(site, top)
  if not py_tops[site] then
    local map = {}
    local infos = vim.fn.glob(site .. "/*.dist-info", false, true)
    vim.list_extend(infos, vim.fn.glob(site .. "/*.egg-info", false, true))
    for _, info in ipairs(infos) do
      local base = vim.fs.basename(info):gsub("%.egg%-info$", ""):gsub("%.dist%-info$", "")
      local dist = normalize(base:match("^(.*)%-%d[%w%+%.%-]*$") or base)
      local tops = read(info .. "/top_level.txt")
      if not tops then -- modern wheels ship RECORD only
        tops = {}
        for _, l in ipairs(read(info .. "/RECORD") or {}) do
          local first = l:match("^([^/,]+)[/,]")
          if first and not first:match("%-info$") and first ~= ".." and first ~= "__pycache__" then
            tops[#tops + 1] = (first:gsub("%.py$", ""))
          end
        end
      end
      for _, t in ipairs(tops) do
        if t ~= "" and not map[t] then map[t] = dist end
      end
    end
    py_tops[site] = map
  end
  return py_tops[site][top] or normalize(top)
end

--- Normalized dependency name owning `fname`, if it is inside an installed package.
function M.dep_of(fname)
  local site, top = fname:match("^(.*/site%-packages)/([^/]+)")
  if site then return python_dist(site, (top:gsub("%.pyi?$", ""))) end
  local npm = fname:match(".*/node_modules/(.*)") -- innermost package when node_modules nest
  if npm then return normalize(npm:match("^@[^/]+/[^/]+") or npm:match("^[^/]+")) end
  local crate = fname:match("/%.cargo/registry/src/[^/]+/([^/]+)/")
  if crate then return normalize(crate:gsub("%-%d+%.%d+%.%d+.*$", "")) end
  local git = fname:match("/%.cargo/git/checkouts/([^/]+)%-%x+/")
  return git and normalize(git) or nil
end

-- Installed for the project: a node_modules must be the project's or an ancestor's (vtsls ships its own
-- typescript); site-packages and cargo's registry are whatever environment the server resolves.
local function in_env(fname, project)
  local base = fname:match("^(.-)/node_modules/")
  return not base or vim.startswith(project .. "/", base .. "/") or vim.startswith(base, project .. "/")
end

---@class hier.Place
---@field tier integer 1 file, 2 project, 3 direct dependency, 4 other installed package, 5 std / bundled with the server
---@field dep? string normalized dependency name

---@param ctx {root_file: string, project: string, direct: table<string, string>}
---@return hier.Place
function M.classify(fname, ctx)
  if fname == ctx.root_file then return { tier = 1 } end
  local dep = M.dep_of(fname)
  if dep and in_env(fname, ctx.project) then return { tier = ctx.direct[dep] and 3 or 4, dep = dep } end
  if vim.startswith(fname, ctx.project .. "/") then return { tier = 2 } end
  return { tier = 5, dep = dep }
end

---@param place hier.Place
---@param settings hier.Settings
function M.visible(place, settings)
  if place.tier == 3 and settings.scope == 3 then return not settings.excluded[place.dep] end
  return place.tier <= settings.scope
end

--- Where a type or symbol lives: "this file", "project", its dependency or "std".
---@param place hier.Place
function M.label(place)
  if place.tier == 1 then return "this file" end
  if place.tier == 2 then return "project" end
  return place.dep or "std"
end

--- Depth name; depth 3 adds how many direct dependencies are searched ("dependencies 25/27").
---@param proj hier.Project
function M.describe(scope, proj, settings)
  if scope ~= 3 then return M.SCOPES[scope] end
  if not proj.config then return M.SCOPES[3] .. " (no config)" end
  local total, on = 0, 0
  for dep in pairs(proj.direct) do
    total = total + 1
    if not settings.excluded[dep] then on = on + 1 end
  end
  return ("%s %d/%d"):format(M.SCOPES[3], on, total)
end

local warned = {} ---@type table<string, true>

--- Depth 3 without a dependency config has nothing to add: say so, once per project and session.
---@param proj hier.Project
function M.warn_missing(scope, proj)
  if scope ~= 3 or proj.config or warned[proj.key] then return end
  warned[proj.key] = true
  local looked = proj.lang == "python" and table.concat(vim.tbl_map(function(c) return c.globs[1] end, PY_CONFIGS), ", ")
    or MANIFEST[proj.lang]
  vim.notify(("No dependency config found in %s%s: search depth 3 adds no dependencies"):format(
    vim.fn.fnamemodify(proj.project, ":~"), looked and (" (looked for " .. looked .. ")") or ""), vim.log.levels.WARN)
end

-- per-project settings ------------------------------------------------------------------------------

---@class hier.Settings
---@field scope integer hierarchy picker depth
---@field symbols integer symbol search depth (2..5; depth 1 is the file scope)
---@field refs integer references / implementations search depth
---@field excluded table<string, boolean> direct dependencies left out of scope 3 (both pickers)

local function load_store()
  local lines = read(STORE)
  local ok, data = pcall(vim.json.decode, lines and table.concat(lines, "\n") or "")
  return ok and type(data) == "table" and data or {}
end

---@return hier.Settings
function M.load(key)
  local s = load_store()[key] or {}
  return { scope = s.scope or 2, symbols = s.symbols or 2, refs = s.refs or 2, excluded = s.excluded or {} }
end

---@param settings hier.Settings
function M.save(key, settings)
  local store = load_store()
  store[key] = { scope = settings.scope, symbols = settings.symbols, refs = settings.refs,
    excluded = next(settings.excluded) and settings.excluded or nil }
  vim.fn.mkdir(vim.fs.dirname(STORE), "p")
  vim.fn.writefile({ vim.json.encode(store) }, STORE)
end

--- Checklist picker (<CR>/<Tab> toggle, <C-a> all / none) for dependencies and symbol kinds.
--- `off` holds the unchecked keys and is updated in place; `done` runs after the picker closes.
---@param items {key: string, text: string, kind?: string}[] `kind` adds the symbol-kind icon
---@param off table<string, true>
function M.checklist(title, items, off, done)
  local function refresh(picker)
    picker.list:set_target()
    picker:find()
  end
  Snacks.picker.pick({
    title = title,
    layout = { preset = "select" },
    finder = function()
      return vim.tbl_map(function(it) return { key = it.key, text = it.text, kind = it.kind } end, items)
    end,
    format = function(item, picker)
      local on = not off[item.key]
      local ret = { { on and "󰄲 " or "󰄱 ", on and "DiagnosticOk" or "Comment" } }
      if item.kind then ret[#ret + 1] = { picker.opts.icons.kinds[item.kind] or "", "SnacksPickerIcon" .. item.kind } end
      ret[#ret + 1] = { item.text }
      return ret
    end,
    confirm = "check_toggle",
    actions = {
      check_toggle = {
        desc = "Toggle",
        action = function(picker, item)
          if item then off[item.key] = (not off[item.key]) or nil end
          refresh(picker)
        end,
      },
      check_all = {
        desc = "Select all / none",
        action = function(picker)
          local any_on = vim.iter(items):any(function(it) return not off[it.key] end)
          for _, it in ipairs(items) do off[it.key] = any_on or nil end
          refresh(picker)
        end,
      },
    },
    win = {
      input = { keys = { ["<Tab>"] = { "check_toggle", mode = { "n", "i" } }, ["<C-a>"] = { "check_all", mode = { "n", "i" } } } },
      list = { keys = { ["<Tab>"] = { "check_toggle" }, ["<C-a>"] = { "check_all" } } }, -- tables: `?` shows the desc
    },
    on_close = function()
      vim.schedule(done)
    end,
  })
end

--- Picker to choose which direct dependencies scope 3 searches. Calls `done` after closing.
---@param proj hier.Project
---@param settings hier.Settings
function M.select(proj, settings, done)
  local names = vim.tbl_keys(proj.direct)
  table.sort(names)
  if #names == 0 then
    vim.notify(proj.config and ("No dependencies declared in " .. proj.config)
      or "No dependency config found for this project", vim.log.levels.WARN)
    return done()
  end
  M.checklist(("Dependencies searched at depth 3 (%s)"):format(proj.config),
    vim.tbl_map(function(n) return { key = n, text = proj.direct[n] } end, names), settings.excluded, done)
end

return M
