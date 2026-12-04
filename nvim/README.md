# LazyVim config

Personal LazyVim setup. It adds a scoped symbol and reference search, plus a
type-hierarchy picker for Python, Rust, and TypeScript/JavaScript.

## Keys

- `<leader>ss` / `<leader>sS`: file / workspace symbols.
- `<leader>ci`: type hierarchy picker.
- `<leader>cs` / `<leader>cI`: structure / hierarchy Trouble sidebar.
- `gr` / `gI`: scoped references / implementations.
- `alt-1`..`alt-6`: switch scope (file, file all, workspace, workspace all, hierarchy, grep).
- `alt-s`: next search depth (file, project, dependencies, environment, all).
- `alt-d`: pick direct dependencies searched at depth 3.
- `alt-k`: pick symbol kinds to show.
- `ctrl-g`: workspace picker: toggle server query / fuzzy filter.

## Language servers

Python uses `pyrefly`; Django files also attach `djls` (structure symbols are
left to pyrefly). Rust uses `rust-analyzer`. TypeScript/JavaScript uses `vtsls`.
Install them on PATH or through Mason.

## Tests

```sh
nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/run.lua
```
