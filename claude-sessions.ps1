<#
.SYNOPSIS
  claude-sessions - remember which Claude Code sessions you have open and reopen them
  after a reboot, as tabs in Windows Terminal.

.DESCRIPTION
  Commands (installed as shims, usable from PowerShell, cmd and Git Bash):
    sessions                       list registered sessions (* open now, o closed)
    sessions add <id> [-Name "x"]  register an existing session (cwd is read from its transcript)
    sessions remove <n|id>         drop a session from the list (n = number shown by 'sessions')
    reopen                         open every registered session that is not running, one tab
                                   each, in the current Windows Terminal window
    reopen -Pick                   choose which ones to open
    reopen -NewWindow              open them in a new window instead
    reopen -DryRun                 print the 'wt' command instead of running it

  How the list is kept (registry: <claude dir>/open-sessions.json):
    - SessionStart hook (hook-start): adds the session (also on --resume and /clear).
    - SessionEnd hook (hook-end): removes it ONLY on a deliberate exit (/exit, Ctrl+D, /clear,
      logout). A reboot, shutdown or closing the tab keeps it: that is the point.
    - Every run also merges Claude Code's own live registry (<claude dir>/sessions/<pid>.json)
      to pick up running sessions and their names.

  The Claude directory is $env:CLAUDE_CONFIG_DIR if set, otherwise ~/.claude.
#>
param(
  [Parameter(Position = 0)][string]$Command = 'list',
  [Parameter(Position = 1)][string]$Target,
  [string]$Name,
  [switch]$Pick,
  [switch]$NewWindow,
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8

$claudeDir = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $HOME '.claude' }
$registry  = Join-Path $claudeDir 'open-sessions.json'
$liveDir   = Join-Path $claudeDir 'sessions'
$markOpen   = [string][char]0x25CF   # filled circle
$markClosed = [string][char]0x25CB   # empty circle

# ---------- registry I/O ----------

function Read-Registry {
  if (-not (Test-Path $registry)) { return @() }
  $txt = [IO.File]::ReadAllText($registry, [Text.Encoding]::UTF8)
  if ([string]::IsNullOrWhiteSpace($txt)) { return @() }
  # ForEach-Object unrolls the array (PS 5.1 returns JSON arrays as a single object)
  return @($txt | ConvertFrom-Json | ForEach-Object { $_ })
}

function Save-Registry($items) {
  # One object per line, serialized one by one: PS 5.1 ConvertTo-Json mangles some arrays.
  $rows = foreach ($i in @($items)) {
    if ($i) {
      [pscustomobject]@{ id = $i.id; cwd = $i.cwd; name = $i.name; pinned = [bool]$i.pinned; since = $i.since } |
        ConvertTo-Json -Compress
    }
  }
  $json = "[`n  " + (@($rows) -join ",`n  ") + "`n]`n"
  if (-not (Test-Path $claudeDir)) { New-Item -ItemType Directory -Path $claudeDir | Out-Null }
  $tmp = "$registry.tmp"
  [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding $false))
  Move-Item $tmp $registry -Force
}

function Invoke-Locked([scriptblock]$Body) {
  $mtx = New-Object Threading.Mutex($false, 'Local\claude-sessions-registry')
  [void]$mtx.WaitOne(10000)
  try { & $Body } finally { $mtx.ReleaseMutex(); $mtx.Dispose() }
}

function New-Entry($id, $cwd, $name, [bool]$pinned) {
  [pscustomobject]@{ id = $id; cwd = $cwd; name = $name; pinned = $pinned; since = (Get-Date).ToString('s') }
}

# ---------- Claude Code data ----------

# Running sessions according to Claude Code: sessionId -> object (pid, cwd, name, nameSource)
function Get-LiveSessions {
  $h = @{}
  if (-not (Test-Path $liveDir)) { return $h }
  foreach ($f in Get-ChildItem $liveDir -Filter *.json) {
    try {
      $j = [IO.File]::ReadAllText($f.FullName, [Text.Encoding]::UTF8) | ConvertFrom-Json
      if (-not $j.sessionId -or -not $j.pid) { continue }
      if (-not (Get-Process -Id $j.pid -ErrorAction SilentlyContinue)) { continue }
      $h[$j.sessionId] = $j
    } catch { }
  }
  return $h
}

# Transcript path: ~/.claude/projects/<cwd with non-alphanumerics as '-'>/<id>.jsonl
function Find-Transcript($cwd, $id) {
  if ($cwd) {
    $p = Join-Path $claudeDir ("projects\" + ($cwd -replace '[^A-Za-z0-9]', '-') + "\$id.jsonl")
    if (Test-Path $p) { return $p }
  }
  $m = Get-ChildItem (Join-Path $claudeDir 'projects') -Filter "$id.jsonl" -Recurse -ErrorAction SilentlyContinue |
       Select-Object -First 1
  if ($m) { return $m.FullName }
  return $null
}

function ConvertFrom-JsonString($s) { return ('"' + $s + '"') | ConvertFrom-Json }

# Session title from the transcript: last /rename (custom-title) wins over the AI title.
function Get-TranscriptTitle($path) {
  $custom = $null; $ai = $null
  foreach ($m in Select-String -Path $path -Pattern '"type":"(custom-title|ai-title)"' -Encoding UTF8) {
    if ($m.Line -match '"customTitle":"((?:[^"\\]|\\.)*)"') { $custom = $Matches[1] }
    elseif ($m.Line -match '"aiTitle":"((?:[^"\\]|\\.)*)"') { $ai = $Matches[1] }
  }
  $t = if ($custom) { $custom } else { $ai }
  if ($t) { return ConvertFrom-JsonString $t }
  return $null
}

# Merge running sessions into the registry and refresh names.
# Name rule: a pinned name (set with 'add -Name') is only replaced by a /rename;
# otherwise the registry follows whatever Claude currently calls the session.
function Sync-Registry($items, $live) {
  $byId = [ordered]@{}
  foreach ($i in $items) { $byId[$i.id] = $i }
  foreach ($v in $live.Values) {
    if (-not $byId.Contains($v.sessionId)) {
      $byId[$v.sessionId] = New-Entry $v.sessionId $v.cwd $v.name $false
      continue
    }
    $e = $byId[$v.sessionId]
    $e.cwd = $v.cwd
    if ($v.name) {
      if ($v.nameSource -eq 'user') { $e.name = $v.name; $e.pinned = $false }
      elseif (-not $e.pinned) { $e.name = $v.name }
    }
  }
  # Closed sessions without a name: read it from the transcript once (then it is stored)
  foreach ($i in $byId.Values) {
    if (-not $i.name -and -not $live.ContainsKey($i.id)) {
      $t = Find-Transcript $i.cwd $i.id
      if ($t) { $i.name = Get-TranscriptTitle $t }
    }
  }
  return @($byId.Values | ForEach-Object { $_ })
}

function Update-Registry {
  $live = Get-LiveSessions
  $items = Invoke-Locked { $x = Sync-Registry (Read-Registry) $live; Save-Registry $x; $x }
  return @{ items = @($items); live = $live }
}

function Show-List($items, $live) {
  if (-not $items.Count) { Write-Host 'No sessions registered.'; return }
  $n = 0
  foreach ($i in $items) {
    $n++
    $mark = if ($live.ContainsKey($i.id)) { $markOpen } else { $markClosed }
    $label = if ($i.name) { $i.name } else { '(unnamed)' }
    Write-Host ('{0,2}. {1} {2}' -f $n, $mark, $label)
    Write-Host ('       {0}  {1}' -f $i.cwd, $i.id) -ForegroundColor DarkGray
  }
  Write-Host "`n$markOpen open now   $markClosed closed ('reopen' opens these)" -ForegroundColor DarkGray
}

function Read-HookInput {
  [Console]::InputEncoding = [Text.Encoding]::UTF8
  $raw = [Console]::In.ReadToEnd()
  if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
  return $raw | ConvertFrom-Json
}

# ---------- commands ----------

switch ($Command) {

  'hook-start' {
    $in = Read-HookInput
    if (-not $in -or -not $in.session_id) { return }
    Invoke-Locked {
      $items = @(Read-Registry)
      if (-not ($items | Where-Object { $_.id -eq $in.session_id })) {
        $items += New-Entry $in.session_id $in.cwd $null $false
      }
      Save-Registry (Sync-Registry $items (Get-LiveSessions))
    }
  }

  'hook-end' {
    $in = Read-HookInput
    if (-not $in -or -not $in.session_id) { return }
    if ($in.reason -in @('prompt_input_exit', 'clear', 'logout')) {
      Invoke-Locked { Save-Registry @(Read-Registry | Where-Object { $_.id -ne $in.session_id }) }
    }
  }

  'list' {
    $r = Update-Registry
    Show-List $r.items $r.live
  }

  'add' {
    if ($Target -notmatch '^[0-9a-fA-F-]{36}$') { throw 'Usage: sessions add <session-id> [-Name "Topic"]' }
    $t = Find-Transcript $null $Target
    if (-not $t) { throw "No transcript found for $Target under $claudeDir\projects" }
    $m = Select-String -Path $t -Pattern '"cwd":"((?:[^"\\]|\\.)*)"' -List -Encoding UTF8
    if (-not $m) { throw 'The transcript does not record a working directory (cwd).' }
    $cwd = ConvertFrom-JsonString $m.Matches[0].Groups[1].Value
    $label = if ($Name) { $Name } else { Get-TranscriptTitle $t }
    Invoke-Locked {
      $items = @(Read-Registry | Where-Object { $_.id -ne $Target })
      $items += New-Entry $Target $cwd $label ([bool]$Name)
      Save-Registry $items
    }
    Write-Host "Added: $label  ($cwd)"
  }

  'remove' {
    if (-not $Target) { throw 'Usage: sessions remove <number|session-id>' }
    Invoke-Locked {
      $items = @(Read-Registry)
      $id = if ($Target -match '^\d+$') {
        $k = [int]$Target - 1
        if ($k -lt 0 -or $k -ge $items.Count) { throw "There is no session #$Target." }
        $items[$k].id
      } else { $Target }
      $before = $items.Count
      $items = @($items | Where-Object { $_.id -ne $id })
      Save-Registry $items
      Write-Host ('Removed: {0}' -f ($before - $items.Count))
    }
  }

  'reopen' {
    $r = Update-Registry
    $candidates = @()
    foreach ($i in $r.items) {
      if ($r.live.ContainsKey($i.id)) { continue }          # already running
      if (-not (Find-Transcript $i.cwd $i.id)) { continue }  # transcript deleted
      $candidates += $i
    }
    if (-not $candidates.Count) { Write-Host 'Nothing to reopen: every registered session is already open.'; return }

    if ($Pick) {
      Show-List $candidates @{}
      $answer = Read-Host 'Numbers to open (Enter = all)'
      if ($answer.Trim()) {
        $nums = $answer -split '[,\s]+' | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ }
        $candidates = @(for ($k = 0; $k -lt $candidates.Count; $k++) { if (($k + 1) -in $nums) { $candidates[$k] } })
      }
      if (-not $candidates.Count) { return }
    }

    # One 'wt' call, one tab per session. Each tab runs PowerShell -NoExit so that leaving
    # Claude drops you in a shell in that folder, as if you had started it by hand.
    $tabs = foreach ($i in $candidates) {
      $title = $(if ($i.name) { $i.name } else { $i.id.Substring(0, 8) }) -replace '[";]', "'"
      'new-tab --title "{0}" --suppressApplicationTitle -d "{1}" powershell -NoLogo -NoExit -Command claude --resume {2}' -f $title, $i.cwd, $i.id
    }
    $window = if ($NewWindow) { 'new' } else { '0' }   # 0 = current (most recently used) window
    $wtArgs = "-w $window " + ($tabs -join ' ; ')
    if ($DryRun) { Write-Host "wt $wtArgs"; return }
    if (-not (Get-Command wt -ErrorAction SilentlyContinue)) { throw 'Windows Terminal (wt.exe) was not found.' }
    Start-Process wt -ArgumentList $wtArgs
    $where = if ($NewWindow) { 'a new window' } else { 'this window' }
    Write-Host ('Opening {0} session(s) as new tabs in {1}.' -f $candidates.Count, $where)
  }

  default { throw "Unknown command '$Command'. Use: list, add, remove, reopen." }
}
