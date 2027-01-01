local lock_path = vim.fn.stdpath("config") .. "/mason-lock.json"

local function read_lock()
  local fd = io.open(lock_path, "r")
  if not fd then
    return {}
  end
  local data = fd:read("*a")
  fd:close()
  local ok, list = pcall(vim.json.decode, data)
  return (ok and type(list) == "table") and list or {}
end

local function write_lock(list)
  table.sort(list)
  local fd = io.open(lock_path, "w")
  if not fd then
    return
  end
  if #list == 0 then
    fd:write("[]\n")
  else
    fd:write("[\n  " .. table.concat(vim.tbl_map(vim.json.encode, list), ",\n  ") .. "\n]\n")
  end
  fd:close()
end

local function update_lock(name, installed)
  local seen = {}
  for _, pkg in ipairs(read_lock()) do
    seen[pkg] = true
  end
  if (seen[name] == true) == installed then
    return
  end
  seen[name] = installed or nil
  write_lock(vim.tbl_keys(seen))
end

return {
  {
    "mason-org/mason.nvim",
    -- Keeps mason-lock.json synced whenever packages are installed or uninstalled in :Mason.
    opts = function(_, opts)
      opts.ensure_installed = opts.ensure_installed or {}
      local seen = {}
      for _, pkg in ipairs(opts.ensure_installed) do
        seen[pkg] = true
      end
      for _, pkg in ipairs(read_lock()) do
        if not seen[pkg] then
          table.insert(opts.ensure_installed, pkg)
        end
      end

      local ok, mr = pcall(require, "mason-registry")
      if ok then
        mr:on("package:install:success", function(pkg)
          vim.schedule(function()
            update_lock(pkg.name, true)
          end)
        end)
        mr:on("package:uninstall:success", function(pkg)
          vim.schedule(function()
            update_lock(pkg.name, false)
          end)
        end)
      end
    end,
  },
}
