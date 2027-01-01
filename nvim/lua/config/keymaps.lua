-- Keymaps are automatically loaded on the VeryLazy event
-- Default keymaps that are always set: https://github.com/LazyVim/LazyVim/blob/main/lua/lazyvim/config/keymaps.lua
-- Add any additional keymaps here

-- Restore pre-0.13 Ctrl+Click go-to-definition (Neovim 0.13+ defaults <C-LeftMouse> to multicursor).
vim.keymap.set("n", "<C-LeftMouse>", "<LeftMouse><C-]>", { desc = "Go to definition (mouse)" })

-- Mouse 4 / Mouse 5: jump list back and forward (matches `:help X1Mouse`).
vim.keymap.set("n", "<X1Mouse>", "<C-o>", { desc = "Jump back (mouse 4)" })
vim.keymap.set("n", "<X2Mouse>", "<C-i>", { desc = "Jump forward (mouse 5)" })
