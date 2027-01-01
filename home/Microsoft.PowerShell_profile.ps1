# Windows PowerShell profile ($PROFILE)
# Works in both PowerShell 7+ (pwsh) and Windows PowerShell 5.1.
# Expects:
#   - starship (winget install Starship.Starship) + home/.config/starship.toml at ~/.config/starship.toml
#   - fzf      (winget install junegunn.fzf) + PSFzf (Install-Module -Name PSFzf -Scope CurrentUser)

# Use UTF-8 without BOM so Nerd Font symbols and fzf output are not garbled.
[Console]::InputEncoding  = [System.Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding           = [System.Text.UTF8Encoding]::new($false)

# --- starship ---
# Uses the `pwsh` profile from starship.toml so right_format modules (status, duration,
# jobs, ram, battery, time) render on the right edge of the top line via $fill.
# Replacing '"--path=' avoids passing --profile to the --continuation call, which rejects it.
if (Get-Command starship -CommandType Application -ErrorAction SilentlyContinue) {
    Invoke-Expression ((& starship init powershell --print-full-init | Out-String) -replace '"--path=', '"--profile=pwsh", "--path=')
    if ((Get-Command Enable-TransientPrompt -ErrorAction SilentlyContinue) -and (Get-Command Set-PSReadLineOption -ErrorAction SilentlyContinue)) {
        Enable-TransientPrompt
    }
}

# --- fzf completions & keybindings (PSFzf) ---
if ((Get-Command fzf -CommandType Application -ErrorAction SilentlyContinue) -and
    (Get-Command Set-PSReadLineKeyHandler -ErrorAction SilentlyContinue) -and
    (Get-Module -ListAvailable -Name PSFzf)) {
    Import-Module PSFzf
    Set-PsFzfOption -PSReadlineChordProvider 'Ctrl+t' `
                    -PSReadlineChordReverseHistory 'Ctrl+r' `
                    -PSReadlineChordSetLocation 'Alt+c' `
                    -TabExpansion
    Set-PSReadLineKeyHandler -Key Tab -ScriptBlock { Invoke-FzfTabCompletion }
}
