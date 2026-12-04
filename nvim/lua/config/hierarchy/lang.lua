-- Treesitter side of the hierarchy picker: find type definitions, their members and their base types.
-- LSP answers "where is X defined"; treesitter answers "what is inside X" (works for any file on disk,
-- including stdlib/site-packages/node_modules that the language server never opened).
local M = {}

local TYPE_KIND = {
  class_definition = "Class", -- python
  struct_item = "Struct", -- rust
  enum_item = "Enum",
  union_item = "Struct",
  trait_item = "Interface",
  class_declaration = "Class", -- typescript / javascript
  abstract_class_declaration = "Class",
  class = "Class",
  interface_declaration = "Interface",
}

local LANGS = { python = true, rust = true, typescript = true, tsx = true, javascript = true }

function M.lang_of(fname)
  local ft = vim.filetype.match({ filename = fname })
  local lang = ft and vim.treesitter.language.get_lang(ft)
  return LANGS[lang] and lang or nil
end

local function loaded_lines(fname)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.api.nvim_buf_get_name(buf) == fname then
      return vim.api.nvim_buf_get_lines(buf, 0, -1, false) -- unsaved edits win over disk
    end
  end
end

---@class hier.File
---@field fname string
---@field lang string
---@field lines string[]
---@field src string
---@field root TSNode

-- std writes `const trait`, `const impl` and `[const] Bound`, which the treesitter grammar predates;
-- blank them with spaces of the same length so byte offsets and LSP positions stay valid
local function blank_const(src)
  return (src:gsub("%[const%]", "       "):gsub("~const%f[^%w_]", "      ")
    :gsub("%f[%w_]const(%s+unsafe%s+trait%f[^%w_])", "     %1")
    :gsub("%f[%w_]const(%s+trait%f[^%w_])", "     %1")
    :gsub("%f[%w_]const(%s+impl%f[^%w_])", "     %1"))
end

---@param cache table<string, hier.File|false>
---@return hier.File?
function M.parse(fname, cache)
  if cache[fname] ~= nil then return cache[fname] or nil end
  cache[fname] = false
  local lang = M.lang_of(fname)
  if not lang then return nil end
  local lines = loaded_lines(fname)
  if not lines then
    local ok, disk = pcall(vim.fn.readfile, fname)
    if not ok then return nil end
    lines = disk
  end
  local src = table.concat(lines, "\n")
  if lang == "rust" then src = blank_const(src) end
  local ok, parser = pcall(vim.treesitter.get_string_parser, src, lang)
  if not ok then return nil end
  local f = { fname = fname, lang = lang, lines = lines, src = src, root = parser:parse()[1]:root() }
  cache[fname] = f
  return f
end

function M.text(f, node)
  return vim.treesitter.get_node_text(node, f.src)
end

-- LSP positions are UTF-16; treesitter columns are bytes.
function M.byte_col(f, pos)
  local ok, col = pcall(vim.str_byteindex, f.lines[pos.line + 1] or "", "utf-16", pos.character, false)
  return ok and col or pos.character
end

function M.lsp_pos(f, row, col)
  local ok, c = pcall(vim.str_utfindex, f.lines[row + 1] or "", "utf-16", col, false)
  return { line = row, character = ok and c or col }
end

local function ascend(f, row, col, types)
  local node = f.root:named_descendant_for_range(row, col, row, col)
  while node and not types[node:type()] do node = node:parent() end
  return node
end

--- Type definition node containing (row, col).
function M.type_at(f, row, col)
  return ascend(f, row, col, TYPE_KIND)
end

--- Rust `impl` block containing (row, col).
function M.impl_at(f, row, col)
  return ascend(f, row, col, { impl_item = true })
end

--- True when (row, col) is on the name of type node `node`.
function M.on_name(node, row, col)
  local name = node:field("name")[1]
  if not name then return false end
  local sr, sc, er, ec = name:range()
  return row >= sr and row <= er and (row ~= sr or col >= sc) and (row ~= er or col <= ec)
end

function M.type_info(f, node)
  local name = node:field("name")[1]
  local row, col = (name or node):start()
  return {
    name = name and M.text(f, name) or "?",
    kind = TYPE_KIND[node:type()] or "Class",
    trait = node:type() == "trait_item",
    fname = f.fname,
    row = row,
    col = col,
  }
end

-- Identifier to send to "go to definition" for a base/trait reference like `pkg.Base`, `Base[T]`, `a::Trait<X>`.
local function name_node(node)
  local t = node:type()
  if t == "identifier" or t == "type_identifier" or t == "property_identifier" then return node end
  local field = ({
    attribute = "attribute", -- python models.Model
    member_expression = "property", -- js a.B
    scoped_type_identifier = "name", -- rust a::B
    nested_type_identifier = "name", -- ts a.B
    subscript = "value", -- python Generic[T]
    generic_type = node:field("type")[1] and "type" or "name", -- rust uses `type`, ts uses `name`
  })[t]
  local child = field and node:field(field)[1]
  return child and name_node(child) or nil
end

--- Row/col of the identifier inside a type reference node, and the identifier text.
function M.name_pos(f, node)
  local n = name_node(node)
  if not n then return nil end
  local row, col = n:start()
  return row, col, M.text(f, n)
end

--- Base types written in the declaration: python superclasses, ts extends/implements, rust supertraits.
---@return {row: integer, col: integer, name: string}[]
function M.bases(f, node)
  local refs = {} ---@type TSNode[]
  local t = node:type()
  if t == "class_definition" then
    local args = node:field("superclasses")[1]
    for child in (args and args:iter_children() or function() end) do
      if child:named() and child:type() ~= "keyword_argument" then refs[#refs + 1] = child end
    end
  elseif t == "trait_item" then
    local bounds = node:field("bounds")[1]
    for child in (bounds and bounds:iter_children() or function() end) do
      if child:named() then refs[#refs + 1] = child end -- removed_trait_bound (?Sized) yields no name
    end
  else
    for child in node:iter_children() do
      local ct = child:type()
      if ct == "class_heritage" then
        for clause in child:iter_children() do
          if clause:type() == "extends_clause" then
            vim.list_extend(refs, clause:field("value"))
          elseif clause:type() == "implements_clause" then
            for ty in clause:iter_children() do
              if ty:named() then refs[#refs + 1] = ty end
            end
          elseif clause:named() then
            refs[#refs + 1] = clause -- javascript: `extends Expr` without an extends_clause node
          end
        end
      elseif ct == "extends_type_clause" then
        vim.list_extend(refs, child:field("type"))
      end
    end
  end
  local out = {}
  for _, ref in ipairs(refs) do
    local n = name_node(ref)
    if n then
      local row, col = n:start()
      out[#out + 1] = { row = row, col = col, name = M.text(f, n) }
    end
  end
  return out
end

local function squash(s, max)
  s = s:gsub("%s+", " ")
  return #s > max and (s:sub(1, max - 1) .. "…") or s
end

local function member(f, name_node_, kind, detail)
  local row, col = name_node_:start()
  return { name = M.text(f, name_node_), kind = kind, detail = detail, fname = f.fname, row = row, col = col }
end

-- python ----------------------------------------------------------------------------------------

local self_attr_query
local function python_self_attrs(f, fn, out, seen)
  local params = fn:field("parameters")[1]
  local first = params and params:named_child(0)
  if not first or first:type() ~= "identifier" then return end -- staticmethod: no self
  local self_name = M.text(f, first)
  self_attr_query = self_attr_query
    or vim.treesitter.query.parse("python", "(assignment left: (attribute object: (identifier) @obj attribute: (identifier) @attr))")
  for _, match in self_attr_query:iter_matches(fn, f.src) do
    local nodes = {}
    for id, captured in pairs(match) do
      nodes[self_attr_query.captures[id]] = type(captured) == "table" and captured[1] or captured
    end
    local attr = nodes.attr and M.text(f, nodes.attr)
    if nodes.obj and M.text(f, nodes.obj) == self_name and attr and not seen[attr] then
      seen[attr] = true
      out[#out + 1] = member(f, nodes.attr, "Field", "instance attribute")
    end
  end
end

local function python_members(f, node)
  local out, seen, attrs = {}, {}, {}
  local body = node:field("body")[1]
  for _, child in ipairs(body and body:named_children() or {}) do
    local def, decorators = child, {}
    if child:type() == "decorated_definition" then
      def = child:field("definition")[1]
      for _, d in ipairs(child:named_children()) do
        if d:type() == "decorator" then decorators[#decorators + 1] = M.text(f, d) end
      end
    end
    local dt = def and def:type()
    if dt == "function_definition" then
      local name = def:field("name")[1]
      local is_prop = false
      for _, d in ipairs(decorators) do
        if d:match("property") or d:match("%.setter") or d:match("%.getter") or d:match("%.deleter") then is_prop = true end
      end
      local sig = M.text(f, def:field("parameters")[1])
      local ret = def:field("return_type")[1]
      if ret then sig = sig .. " -> " .. M.text(f, ret) end
      if name and not seen[M.text(f, name)] then -- property setter/deleter repeat the name
        seen[M.text(f, name)] = true
        out[#out + 1] = member(f, name, is_prop and "Property" or "Method", squash(sig, 60))
      end
      python_self_attrs(f, def, attrs, {})
    elseif dt == "class_definition" then
      out[#out + 1] = member(f, def:field("name")[1], "Class", "nested class")
    elseif dt == "expression_statement" then
      local a = def:named_child(0)
      local left = a and a:type() == "assignment" and a:field("left")[1]
      if left and left:type() == "identifier" and not seen[M.text(f, left)] then
        seen[M.text(f, left)] = true
        local ty = a:field("type")[1]
        out[#out + 1] = member(f, left, "Property", ty and M.text(f, ty) or "class attribute")
      end
    end
  end
  for _, m in ipairs(attrs) do
    if not seen[m.name] then
      seen[m.name] = true
      out[#out + 1] = m
    end
  end
  for _, m in ipairs(out) do -- `__x` is name-mangled: private to the class that declares it
    m.hidden = (m.name:find("^__") and not m.name:find("__$")) and true or nil
  end
  return out
end

-- rust ------------------------------------------------------------------------------------------

local function rust_items(f, body, out)
  local hidden = false -- `#[doc(hidden)]` / `#[unstable]` on the item: not usable from stable code
  for _, child in ipairs(body and body:named_children() or {}) do
    local t, m = child:type(), nil
    if t == "attribute_item" then
      local a = M.text(f, child)
      hidden = hidden or a:find("doc%s*%(%s*hidden") ~= nil or a:find("^#%[%s*unstable") ~= nil
    elseif t == "function_item" or t == "function_signature_item" then
      local params = child:field("parameters")[1]
      local first = params and params:named_child(0)
      local is_method = first and first:type() == "self_parameter"
      local sig = params and M.text(f, params) or "()"
      local ret = child:field("return_type")[1]
      if ret then sig = sig .. " -> " .. M.text(f, ret) end
      if t == "function_signature_item" then sig = sig .. "  (required)" end
      m = member(f, child:field("name")[1], is_method and "Method" or "Function", squash(sig, 60))
    elseif t == "const_item" then
      m = member(f, child:field("name")[1], "Constant", "const")
    elseif t == "associated_type" or t == "type_item" then
      m = member(f, child:field("name")[1], "TypeParameter", "type")
    end
    if m then
      m.hidden = hidden or nil
      out[#out + 1] = m
    end
    if t ~= "attribute_item" and not t:find("comment") then hidden = false end
  end
end

local function rust_members(f, node)
  local out = {}
  local t = node:type()
  local body = node:field("body")[1]
  if t == "trait_item" then
    rust_items(f, body, out)
  elseif body and body:type() == "field_declaration_list" then
    for _, field in ipairs(body:named_children()) do
      if field:type() == "field_declaration" then
        local ty = field:field("type")[1]
        out[#out + 1] = member(f, field:field("name")[1], "Field", ty and M.text(f, ty))
      end
    end
  elseif body and body:type() == "ordered_field_declaration_list" then
    for i, ty in ipairs(body:field("type")) do
      local m = member(f, ty, "Field", M.text(f, ty))
      m.name = tostring(i - 1)
      out[#out + 1] = m
    end
  elseif body and body:type() == "enum_variant_list" then
    for _, v in ipairs(body:named_children()) do
      if v:type() == "enum_variant" then out[#out + 1] = member(f, v:field("name")[1], "EnumMember", "variant") end
    end
  end
  return out
end

--- Members of a rust `impl` block.
function M.impl_members(f, impl)
  local out = {}
  rust_items(f, impl:field("body")[1], out)
  return out
end

-- typescript / javascript -------------------------------------------------------------------------

local function ts_members(f, node)
  local out = {}
  local body = node:field("body")[1]
  for _, child in ipairs(body and body:named_children() or {}) do
    local t, m = child:type(), nil
    local name = child:field("name")[1] or child:field("property")[1] -- js field_definition uses `property`
    if name and (t == "method_definition" or t == "method_signature" or t == "abstract_method_signature") then
      local accessor
      for tok in child:iter_children() do
        if not tok:named() and (tok:type() == "get" or tok:type() == "set") then accessor = tok:type() end
      end
      local params = child:field("parameters")[1]
      local sig = params and M.text(f, params) or ""
      local ret = child:field("return_type")[1]
      if ret then sig = sig .. M.text(f, ret) end
      if accessor then
        m = member(f, name, "Property", accessor .. "ter")
      else
        local ctor = M.text(f, name) == "constructor"
        m = member(f, name, ctor and "Constructor" or "Method", squash(sig, 60))
      end
    elseif name and (t == "public_field_definition" or t == "field_definition" or t == "property_signature") then
      local ty = child:field("type")[1]
      m = member(f, name, "Property", ty and squash(M.text(f, ty):gsub("^:%s*", ""), 40))
    end
    if m then -- `private x` / `#x` cannot be reached from a subclass
      m.hidden = name:type() == "private_property_identifier" or vim.iter(child:named_children()):any(function(c)
        return c:type() == "accessibility_modifier" and M.text(f, c) == "private"
      end) or nil
      out[#out + 1] = m
    end
  end
  return out
end

function M.members(f, node)
  if f.lang == "python" then return python_members(f, node) end
  if f.lang == "rust" then return rust_members(f, node) end
  return ts_members(f, node)
end

--- First rust trait named `name` declared anywhere in the file (derive macros live next to their trait in std).
local trait_query
function M.find_trait(f, name)
  local found
  trait_query = trait_query or vim.treesitter.query.parse("rust", "(trait_item name: (type_identifier) @name)")
  for _, node in trait_query:iter_captures(f.root, f.src) do
    if M.text(f, node) == name then
      found = node:parent()
      break
    end
  end
  return found
end

return M
