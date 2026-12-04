return {
  {
    "bluz71/vim-moonfly-colors",
    name = "moonfly",
    lazy = false,
    priority = 1000,
    init = function()
      -- Enable moonfly's built-in transparency for the main buffer
      vim.g.moonflyTransparent = true

      vim.api.nvim_create_autocmd("ColorScheme", {
        pattern = "moonfly",
        callback = function()
          -- Cursorline styling from previous step
          vim.api.nvim_set_hl(0, "CursorLine", { bg = "#11141c" })
          vim.api.nvim_set_hl(0, "CursorLineNr", { fg = "#e0d000", bold = true })

          -- Floating Windows Background & Borders
          -- #0e1015 gives an elevated, solid dark slate that stands out over transparent code
          vim.api.nvim_set_hl(0, "NormalFloat", { bg = "#0e1015", fg = "#feffff" })

          -- Distinct border matching your Ghostty blue/grey palette
          vim.api.nvim_set_hl(0, "FloatBorder", { bg = "#0e1015", fg = "#3060b0" })
          vim.api.nvim_set_hl(0, "FloatTitle", { bg = "#0e1015", fg = "#e0d000", bold = true })

          -- Completion menu (nvim-cmp / blink.cmp) overlays
          vim.api.nvim_set_hl(0, "Pmenu", { bg = "#0e1015", fg = "#dbded8" })
          vim.api.nvim_set_hl(0, "PmenuSel", { bg = "#283040", fg = "#ffffff", bold = true })
          vim.api.nvim_set_hl(0, "PmenuBorder", { bg = "#0e1015", fg = "#3060b0" })
        end,
      })
    end,
    config = function()
      vim.cmd([[colorscheme moonfly]])
    end,
  },
  {
    "LazyVim/LazyVim",
    opts = {
      colorscheme = "moonfly",
    },
  },
}
