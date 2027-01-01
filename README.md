# config

Personal configuration files for my development environment: Neovim, shell, Vim, CS:GO, and a small file helper.

## Contents

### `nvim/`

Neovim config built on [LazyVim](https://github.com/LazyVim/LazyVim). Adds a unified symbol search with project-aware scopes (file, project, dependencies, environment, all), the same scopes for LSP references on `gr` and implementations on `gI`, a type hierarchy picker/sidebar, and tuned Python, Rust, and Django LSP setups.

### `home/`

Shell and terminal setup: `.zshrc` (oh-my-zsh + starship), `Microsoft.PowerShell_profile.ps1` (Windows PowerShell with starship `pwsh` profile and `PSFzf`), `.config/starship.toml`, `.p10k.zsh.old` (previous powerlevel10k prompt, unused), `.vimrc`, and a Dockerfile that builds an Ubuntu dev container with zsh, uv, Rust, Node, bun, and SDKMAN.

### `csgo/`

CS:GO `autoexec.cfg` with buy binds and gameplay settings.

### `cedit`

Bash helper that creates missing parent directories and files, then opens them in `$VISUAL`, `$EDITOR`, or nvim. Run `./cedit --help`.

## Usage

Copy or symlink the parts you need. For Neovim:

```sh
ln -s "$PWD/nvim" ~/.config/nvim
nvim
```

For `cedit`, put it on your `PATH` or call it directly.

For Windows PowerShell, copy `home/.config/starship.toml` to `$HOME\.config\starship.toml` and `home/Microsoft.PowerShell_profile.ps1` to `$PROFILE` (after installing `Starship.Starship` and `junegunn.fzf` via `winget`, plus `Install-Module -Name PSFzf -Scope CurrentUser`).

## License

Apache 2.0 — see `LICENSE`.
