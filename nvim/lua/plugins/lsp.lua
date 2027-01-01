local function django_root(bufnr, on_dir)
  local root = vim.fs.root(bufnr, "manage.py")
  if root then on_dir(root) end
end

return {
  {
    "neovim/nvim-lspconfig",
    opts = {
      servers = {
        -- `gr` / `gI` keep LazyVim's finders, plus the depth scopes of the unified search.
        ["*"] = {
          keys = {
            { "gr", function() require("config.scopes").references() end, desc = "References (scoped)", nowait = true },
            { "gI", function() require("config.scopes").implementations() end, desc = "Implementations (scoped)" },
          },
        },

        -- 1. Disable LazyVim's default Python LSPs completely
        pyright = false,
        basedpyright = false,

        -- 2. Enable Pyrefly as your active Python language server
        pyrefly = {
          -- Pyrefly uses the active virtualenv/environment pyrefly binary by default
          cmd = { "pyrefly", "lsp" },
          -- Set custom root markers if needed (defaults to pyrefly.toml, pyproject.toml, .git, etc.)
        },

        -- Django language servers: only attach inside a Django project (a root with manage.py).
        -- Not calling on_dir() means the server does not start for this buffer.
        djls = {
          root_dir = django_root,
          -- djls returns empty/invalid-request for document symbols, which blanks the Trouble
          -- structure sidebar; leave symbols to pyrefly.
          on_attach = function(client)
            client.server_capabilities.documentSymbolProvider = false
          end,
        },
        djlsp = {
          root_dir = django_root,
        },
      },
    },
  },

  -- rust-analyzer returns at most 128 workspace symbols, in name order: at depth 3/4 of the symbol
  -- search (<leader>sS, alt-s) common names like `new` lost most exact matches to that cut.
  -- LazyVim's lang.rust disables lspconfig's rust_analyzer, so configure it through rustaceanvim.
  {
    "mrcjkb/rustaceanvim",
    optional = true,
    opts = {
      server = {
        default_settings = {
          ["rust-analyzer"] = {
            workspace = { symbol = { search = { limit = 4096 } } },
          },
        },
      },
    },
  },

  -- 3. Prevent mason-lspconfig from force-downloading pyright/basedpyright on launch
  {
    "mason-org/mason-lspconfig.nvim",
    opts = function(_, opts)
      -- Strip pyright and basedpyright out of mason-lspconfig's ensure_installed list
      opts.ensure_installed = vim.tbl_filter(function(server)
        return server ~= "pyright" and server ~= "basedpyright"
      end, opts.ensure_installed or {})

      -- Prevent mason-lspconfig from automatically pulling missing servers
      -- opts.automatic_installation = false
    end,
  },

  -- Treesitter parser for Gradle Groovy DSL (build.gradle / settings.gradle).
  { "nvim-treesitter/nvim-treesitter", opts = { ensure_installed = { "groovy" } } },
}
