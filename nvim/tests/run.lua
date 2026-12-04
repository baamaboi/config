-- Headless self-check. Run from nvim/: nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/run.lua
local script = debug.getinfo(1, "S").source:sub(2)
local root = vim.fs.dirname(vim.fs.dirname(script))
vim.opt.rtp:prepend(root)

local Deps = require("config.hierarchy.deps")
local Lang = require("config.hierarchy.lang")
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")

local function write(path, lines)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile(lines, path)
end

local function check(label, got, want)
  if not vim.deep_equal(got, want) then
    error(("%s: got %s, want %s"):format(label, vim.inspect(got), vim.inspect(want)))
  end
  print("ok " .. label)
end

local function keys(t)
  local out = {}
  for k in pairs(t) do
    out[#out + 1] = k
  end
  table.sort(out)
  return out
end

-- Python requirements: VCS URLs without #egg must not become a "git" package.
local py = tmp .. "/py"
write(py .. "/requirements.txt", {
  "git+https://example.com/repo.git",
  "git+https://example.com/repo2.git#egg=eggdep",
  "direct==1.0",
})
local p = Deps.project("python", py .. "/app.py", py)
check("python VCS requirements", keys(p.direct), { "direct", "eggdep" })

-- setup.cfg multi-line lists.
local cfg = tmp .. "/cfg"
write(cfg .. "/setup.cfg", {
  "[options]",
  "install_requires =",
  "    foo>=1",
  "    bar==2",
  "[options.extras_require]",
  "test =",
  "    baz",
})
check("setup.cfg list", keys(Deps.project("python", cfg .. "/app.py", cfg).direct), { "bar", "baz", "foo" })

-- Cargo renamed dependencies, inline and table form.
local rs = tmp .. "/rs"
write(rs .. "/Cargo.toml", {
  "[dependencies]",
  'renamed = { package = "real-name", version = "1" }',
  "[target.'cfg(unix)'.dependencies]",
  'libc = "0.2"',
  "[dependencies.serde]",
  'version = "1"',
  "[dependencies.tabled]",
  'package = "table-real"',
})
check(
  "cargo dependencies",
  keys(Deps.project("rust", rs .. "/a.rs", rs).direct),
  { "libc", "real-name", "serde", "table-real" }
)

-- package.json direct dependencies.
local js = tmp .. "/js"
write(
  js .. "/package.json",
  { '{"dependencies":{"@scope/pkg":"1","react":"18"},"devDependencies":{"typescript":"5"}}' }
)
check(
  "package.json dependencies",
  keys(Deps.project("typescript", js .. "/a.ts", js).direct),
  { "@scope/pkg", "react", "typescript" }
)

-- Legacy egg-info names.
local site = tmp .. "/site-packages"
write(site .. "/foo.egg-info/top_level.txt", { "foo" })
write(site .. "/foo/__init__.py", { "" })
write(site .. "/bar-1.2-py3.9.egg-info/top_level.txt", { "bar" })
write(site .. "/bar/__init__.py", { "" })
check("egg-info name", Deps.dep_of(site .. "/foo/__init__.py"), "foo")
check("versioned egg-info name", Deps.dep_of(site .. "/bar/__init__.py"), "bar")

-- Treesitter: Python members and bases.
local pyfile = tmp .. "/a.py"
write(pyfile, {
  "class Base:",
  "    x: int = 1",
  "    def m(self, y: str) -> None:",
  "        self.z = y",
  "class Child(Base):",
  "    def m(self): pass",
})
local pf = assert(Lang.parse(pyfile, {}))
local child = assert(Lang.type_at(pf, 4, 6))
check("python child members", Lang.members(pf, child)[1].name, "m")
check("python bases", Lang.bases(pf, child)[1].name, "Base")
local base = assert(Lang.type_at(pf, 0, 6))
local base_members = Lang.members(pf, base)
check("python base members", { base_members[1].name, base_members[2].name, base_members[3].name }, { "x", "m", "z" })

-- Treesitter: Rust members and supertraits.
local rsfile = tmp .. "/a.rs"
write(rsfile, {
  "trait A {}",
  "trait B: A {}",
  "struct S { field: i32 }",
  "impl A for S { fn a(&self) {} }",
})
local rf = assert(Lang.parse(rsfile, {}))
local s = assert(Lang.type_at(rf, 2, 7))
check("rust field", Lang.members(rf, s)[1].name, "field")
local b = assert(Lang.type_at(rf, 1, 6))
check("rust supertrait", Lang.bases(rf, b)[1].name, "A")

vim.fn.delete(tmp, "rf")
print("all tests passed")
