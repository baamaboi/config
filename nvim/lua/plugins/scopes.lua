-- Unified search keymaps. Logic lives in lua/config/scopes.lua and lua/config/hierarchy/.
local function scope(i)
  return function() require("config.scopes").open(i) end
end

return {
  {
    "ibhagwan/fzf-lua",
    opts = {
      -- pyrefly returns nothing for queries under 3 chars; keep the fuzzy (ctrl-g) picker open on empty results
      lsp = { workspace_symbols = { no_autoclose = true } },
    },
    keys = {
      { "<leader>ss", scope(1), desc = "Goto Symbol (unified)" },
      { "<leader>sS", scope(3), desc = "Goto Symbol (Workspace, unified)" },
      { "<leader>ci", scope(5), desc = "Inheritance / Implementations" },
      { "<leader>sf", function() require("fzf-lua").lsp_finder() end, desc = "LSP Finder (defs/refs/impls/types)" },
    },
  },
  -- <leader>cs: Trouble sidebar. `H` switches to the hierarchy view, `S` back to structure, `T` cycles search depth.
  {
    "folke/trouble.nvim",
    opts = function(_, opts)
      local function switch(mode)
        return {
          action = function(view)
            view:close()
            require("trouble").open({ mode = mode, focus = true })
          end,
          desc = "Switch to " .. mode,
        }
      end
      -- 30 columns (Trouble's default) clipped long names; use 30% of the editor width
      local win = { position = "right", size = 0.3 }
      opts.modes = vim.tbl_deep_extend("force", opts.modes or {}, {
        structure = {
          desc = "structure (default tier)",
          mode = "lsp_document_symbols",
          focus = false,
          win = win,
          -- pyrefly answers with no symbols while still loading a file; open anyway, it fills on the next cursor move
          open_no_results = true,
          warn_no_results = false,
          format = "{kind_icon} {symbol.name} {pos}", -- drop the source-line text that duplicated the name
          filter = function(items) return require("config.scopes").trouble_filter(items) end,
          keys = { H = switch("hierarchy") },
        },
        hierarchy = {
          desc = "inheritance / implementations",
          source = "hierarchy",
          focus = false,
          auto_refresh = false, -- LSP walk is synchronous; refresh with `r`
          win = win,
          sort = { "order" },
          format = "{kind_icon} {label} {hl:Comment}{basename}{hl} {pos}",
          keys = {
            S = switch("structure"),
            T = {
              action = function(view)
                require("config.hierarchy").cycle_scope()
                view:refresh()
              end,
              desc = "Cycle search depth (file / project / deps / env / all)",
            },
          },
        },
      })
    end,
    config = function(_, opts)
      require("trouble.sources").register("hierarchy", require("config.hierarchy").trouble_source)
      require("trouble").setup(opts)
    end,
    keys = {
      { "<leader>cs", "<cmd>Trouble structure toggle<cr>", desc = "Structure sidebar (Trouble)" },
      { "<leader>cI", "<cmd>Trouble hierarchy toggle<cr>", desc = "Hierarchy sidebar (Trouble)" },
    },
  },
  -- hierarchy picker parses Rust supertrait bounds with treesitter
  { "nvim-treesitter/nvim-treesitter", opts = { ensure_installed = { "rust" } } },
}
