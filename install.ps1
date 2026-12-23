<#
.SYNOPSIS
  Install (or uninstall) claude-sessions for the current Windows user. No admin rights needed.

.DESCRIPTION
  Install:
    1. Copies claude-sessions.ps1 to <claude dir>\claude-sessions\.
    2. Writes the 'sessions' and 'reopen' shims (.cmd for PowerShell/cmd, extensionless for
       Git Bash) to -BinDir (default ~/.local/bin, where the native Claude Code installer
       already puts 'claude'), and adds that folder to the user PATH if it is missing.
    3. Adds the SessionStart/SessionEnd hooks to <claude dir>\settings.json, keeping every
       other setting and hook. A timestamped backup of settings.json is written first.
    4. Registers claude-sessions:// links for the current user (HKCU), so that a link in your
       notes opens a session. -SkipLinks leaves this out.
  Running it again updates the script and leaves exactly one copy of each hook.

  Uninstall (-Uninstall): removes the hooks, shims and script. The session list
  (open-sessions.json) is kept unless -Purge is given.

  -SkipPath leaves the user PATH alone.

  When run from a clone, the script next to this file is installed. When run without a
  local copy (downloaded on the fly), claude-sessions.ps1 is fetched from GitHub at -Ref.

.EXAMPLE
  .\install.ps1
.EXAMPLE
  .\install.ps1 -Uninstall -Purge
#>
param(
  [switch]$Uninstall,
  [switch]$Purge,
  [string]$BinDir = (Join-Path $HOME '.local\bin'),
  [string]$Ref = 'main',
  [switch]$SkipPath,
  [switch]$SkipLinks
)

$ErrorActionPreference = 'Stop'
$repo       = 'brucergb/claude-sessions'
$claudeDir  = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $HOME '.claude' }
$installDir = Join-Path $claudeDir 'claude-sessions'
$scriptPath = Join-Path $installDir 'claude-sessions.ps1'
$settings   = Join-Path $claudeDir 'settings.json'
$linkKey    = 'HKCU:\Software\Classes\claude-sessions'
$marker     = 'claude-sessions.ps1'   # how our hook entries are recognised

# ---------- minimal JSON writer (2-space indent, keeps key order and non-ASCII text) ----------
# PS 5.1 ConvertTo-Json uses odd indentation and escapes characters like ' < > &, which
# would rewrite the user's whole settings.json. This writer only changes what we change.

function ConvertTo-JsonText($v, [int]$level = 0) {
  $pad = '  ' * $level; $pad1 = '  ' * ($level + 1)
  if ($null -eq $v) { return 'null' }
  if ($v -is [bool]) { return $(if ($v) { 'true' } else { 'false' }) }
  if ($v -is [string] -or $v -is [char] -or $v -is [datetime]) {
    $s = [string]$v
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append('"')
    foreach ($c in $s.ToCharArray()) {
      switch ($c) {
        '"'  { [void]$sb.Append('\"') }
        '\'  { [void]$sb.Append('\\') }
        "`n" { [void]$sb.Append('\n') }
        "`r" { [void]$sb.Append('\r') }
        "`t" { [void]$sb.Append('\t') }
        default {
          if ([int]$c -lt 0x20) { [void]$sb.AppendFormat('\u{0:x4}', [int]$c) } else { [void]$sb.Append($c) }
        }
      }
    }
    [void]$sb.Append('"')
    return $sb.ToString()
  }
  if ($v -is [int] -or $v -is [long] -or $v -is [double] -or $v -is [decimal] -or $v -is [single]) {
    return ([IFormattable]$v).ToString($null, [Globalization.CultureInfo]::InvariantCulture)
  }
  if ($v -is [Collections.IDictionary]) {
    $keys = @($v.Keys)
    if (-not $keys.Count) { return '{}' }
    $parts = foreach ($k in $keys) { $pad1 + (ConvertTo-JsonText ([string]$k)) + ': ' + (ConvertTo-JsonText $v[$k] ($level + 1)) }
    return "{`n" + ($parts -join ",`n") + "`n$pad}"
  }
  if ($v -is [Collections.IEnumerable]) {
    $arr = @($v)
    if (-not $arr.Count) { return '[]' }
    $parts = foreach ($x in $arr) { $pad1 + (ConvertTo-JsonText $x ($level + 1)) }
    return "[`n" + ($parts -join ",`n") + "`n$pad]"
  }
  if ($v -is [psobject]) {
    $props = @($v.PSObject.Properties | Where-Object { $_.MemberType -eq 'NoteProperty' })
    if (-not $props.Count) { return '{}' }
    $parts = foreach ($p in $props) { $pad1 + (ConvertTo-JsonText $p.Name) + ': ' + (ConvertTo-JsonText $p.Value ($level + 1)) }
    return "{`n" + ($parts -join ",`n") + "`n$pad}"
  }
  return ConvertTo-JsonText ([string]$v) $level
}

function Read-Settings {
  if (-not (Test-Path $settings)) { return [pscustomobject]@{} }
  $txt = [IO.File]::ReadAllText($settings, [Text.Encoding]::UTF8)
  if ([string]::IsNullOrWhiteSpace($txt)) { return [pscustomobject]@{} }
  try { return $txt | ConvertFrom-Json }
  catch { throw "Could not parse $settings ($($_.Exception.Message)). Nothing was changed; fix the file or add the hooks by hand (see README)." }
}

function Save-Settings($obj) {
  $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
  if (Test-Path $settings) {
    Copy-Item $settings "$settings.bak-$stamp"
    Write-Host "  backup: $settings.bak-$stamp"
  }
  $text = (ConvertTo-JsonText $obj) + "`n"
  [void]($text | ConvertFrom-Json)   # sanity check: never write something we cannot read back
  [IO.File]::WriteAllText($settings, $text, (New-Object Text.UTF8Encoding $false))
}

function Get-Prop($obj, $name) {
  $p = $obj.PSObject.Properties[$name]; if ($p) { return $p.Value }; return $null
}
function Set-Prop($obj, $name, $value) {
  if ($obj.PSObject.Properties[$name]) { $obj.$name = $value }
  else { $obj | Add-Member -NotePropertyName $name -NotePropertyValue $value }
}

# Remove our hook commands from one event; drop groups that end up empty.
function Remove-OurHooks($groups) {
  $out = @()
  foreach ($g in @($groups)) {
    if (-not $g) { continue }
    $hooks = @(@(Get-Prop $g 'hooks') | Where-Object { $_ -and -not ([string](Get-Prop $_ 'command')).Contains($marker) })
    if ($hooks.Count) { Set-Prop $g 'hooks' $hooks; $out += $g }
  }
  return ,$out
}

function Update-Hooks([bool]$add) {
  $cfg = Read-Settings
  $hooks = Get-Prop $cfg 'hooks'
  if (-not $hooks) { $hooks = [pscustomobject]@{}; Set-Prop $cfg 'hooks' $hooks }
  foreach ($evt in @(@{ name = 'SessionStart'; cmd = 'hook-start' }, @{ name = 'SessionEnd'; cmd = 'hook-end' })) {
    $groups = Remove-OurHooks (Get-Prop $hooks $evt.name)
    if ($add) {
      $groups += [pscustomobject]@{
        hooks = @([pscustomobject]@{
          type    = 'command'
          command = "powershell -NoProfile -ExecutionPolicy Bypass -File `"$scriptPath`" $($evt.cmd)"
          shell   = 'powershell'
          timeout = 15
        })
      }
    }
    if ($groups.Count) { Set-Prop $hooks $evt.name $groups }
    elseif ($hooks.PSObject.Properties[$evt.name]) { $hooks.PSObject.Properties.Remove($evt.name) }
  }
  if (-not @($hooks.PSObject.Properties).Count) { $cfg.PSObject.Properties.Remove('hooks') }
  Save-Settings $cfg
}

function Write-Shims {
  if (-not (Test-Path $BinDir)) { New-Item -ItemType Directory -Path $BinDir | Out-Null }
  $ascii = New-Object Text.UTF8Encoding $false
  $ps = "powershell -NoProfile -ExecutionPolicy Bypass -File `"$scriptPath`""
  $bashPath = $scriptPath -replace '\\', '/'
  [IO.File]::WriteAllText((Join-Path $BinDir 'sessions.cmd'), "@$ps %*`r`n", $ascii)
  [IO.File]::WriteAllText((Join-Path $BinDir 'reopen.cmd'),   "@$ps reopen %*`r`n", $ascii)
  [IO.File]::WriteAllText((Join-Path $BinDir 'sessions'), "#!/bin/sh`nexec powershell -NoProfile -ExecutionPolicy Bypass -File `"$bashPath`" `"`$@`"`n", $ascii)
  [IO.File]::WriteAllText((Join-Path $BinDir 'reopen'),   "#!/bin/sh`nexec powershell -NoProfile -ExecutionPolicy Bypass -File `"$bashPath`" reopen `"`$@`"`n", $ascii)
}

function Remove-Shims {
  foreach ($f in 'sessions.cmd', 'reopen.cmd', 'sessions', 'reopen') {
    $p = Join-Path $BinDir $f
    # only delete files we wrote
    if ((Test-Path $p) -and ([IO.File]::ReadAllText($p)).Contains($marker)) { Remove-Item $p }
  }
}

function Confirm-Path {
  $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
  $entries = @($userPath -split ';' | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') })
  if ($entries -notcontains $BinDir.TrimEnd('\')) {
    $new = (@($entries) + $BinDir) -join ';'
    [Environment]::SetEnvironmentVariable('Path', $new, 'User')
    Write-Host "  added $BinDir to your user PATH (open a new terminal to use the commands)"
  }
}

function Register-Links {
  New-Item "$linkKey\shell\open\command" -Force | Out-Null
  Set-Item $linkKey 'URL:claude-sessions'
  Set-ItemProperty $linkKey 'URL Protocol' ''
  # conhost --headless: '-WindowStyle Hidden' still flashes a window when Windows Terminal is
  # the default terminal.
  # With -File, whatever the link contains is only an argument, never code; 'open' then
  # accepts nothing but a session id.
  Set-Item "$linkKey\shell\open\command" "`"$env:SystemRoot\System32\conhost.exe`" --headless `"$PSHOME\powershell.exe`" -NoProfile -ExecutionPolicy Bypass -File `"$scriptPath`" open `"%1`""
}

function Unregister-Links {
  $cmd = (Get-Item "$linkKey\shell\open\command" -ErrorAction SilentlyContinue)
  # only remove the registration that points to this installation
  if ($cmd -and ([string]$cmd.GetValue('')).Contains($scriptPath)) { Remove-Item $linkKey -Recurse; Write-Host '  claude-sessions:// links unregistered' }
}

# ---------- main ----------

if ($Uninstall) {
  Write-Host 'Uninstalling claude-sessions...'
  if (Test-Path $settings) { Update-Hooks $false; Write-Host '  hooks removed from settings.json' }
  if (Test-Path $scriptPath) { & powershell -NoProfile -ExecutionPolicy Bypass -File $scriptPath auto off }
  Unregister-Links
  Remove-Shims; Write-Host "  shims removed from $BinDir"
  if (Test-Path $installDir) { Remove-Item $installDir -Recurse -Force; Write-Host "  removed $installDir" }
  $reg = Join-Path $claudeDir 'open-sessions.json'
  $closedLog = Join-Path $claudeDir 'closed-sessions.json'
  if ($Purge -and (Test-Path $closedLog)) { Remove-Item $closedLog }
  if ($Purge -and (Test-Path $reg)) { Remove-Item $reg; Write-Host '  session list deleted' }
  elseif (Test-Path $reg) { Write-Host "  kept the session list: $reg (use -Purge to delete it)" }
  Write-Host 'Done.'
  return
}

Write-Host 'Installing claude-sessions...'
if (-not (Test-Path $installDir)) { New-Item -ItemType Directory -Path $installDir -Force | Out-Null }

$local = if ($PSScriptRoot) { Join-Path $PSScriptRoot 'claude-sessions.ps1' } else { $null }
if ($local -and (Test-Path $local)) {
  Copy-Item $local $scriptPath -Force
  Write-Host "  script: $scriptPath (from $PSScriptRoot)"
} else {
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  $url = "https://raw.githubusercontent.com/$repo/$Ref/claude-sessions.ps1"
  Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $scriptPath
  Write-Host "  script: $scriptPath (downloaded from $url)"
}

Write-Shims
Write-Host "  commands: sessions, reopen -> $BinDir"
if (-not $SkipPath) { Confirm-Path }

Update-Hooks $true
Write-Host "  hooks: SessionStart + SessionEnd in $settings"

if (-not $SkipLinks) { Register-Links; Write-Host '  links: claude-sessions://open/<id>' }

if ($null -eq (Get-Prop (Read-Settings) 'cleanupPeriodDays')) {
  Write-Host ''
  Write-Host "Note: Claude Code deletes conversations unused for 30 days, even if they are listed here."
  Write-Host "To keep them longer, add for example `"cleanupPeriodDays`": 365 to $settings"
}

Write-Host ''
Write-Host 'Done. Sessions you open from now on are tracked automatically.'
Write-Host "Sessions that are already running are picked up the first time you run 'sessions'."
Write-Host "To restore them when Windows Terminal starts, like a browser: sessions auto on"
Write-Host "Try: sessions    |    reopen -DryRun"
