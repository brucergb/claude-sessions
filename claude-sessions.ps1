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
    reopen -Now                    start Claude in every tab right away (by default, when there
                                   are several, each tab waits for Enter)
    reopen -Last                   reopen the last session you closed (repeat for the previous)
    sessions auto on|direct|off    offer to restore (on), or restore without asking (direct),
                                   when Windows Terminal starts
    reopen -DryRun                 print the 'wt' command instead of running it
    sessions tasks <folder>|off    folder of Markdown notes (e.g. an Obsidian vault) with tasks
                                   that link to sessions; finishing the task drops the session
    sessions open <id|link>        open one session, or bring its tab to the front. This is what
                                   claude-sessions://open/<id> links run

  How the list is kept (registry: <claude dir>/open-sessions.json):
    - SessionStart hook (hook-start): adds the session (also on --resume and /clear).
    - SessionEnd hook (hook-end): removes it on a deliberate exit (/exit, Ctrl+D, /clear,
      logout), or when its tab was closed while the terminal stayed open. Closing the whole
      terminal, a shutdown or a reboot keeps it: that is the point.
    - Removed sessions go to <claude dir>/closed-sessions.json (last 25) for 'reopen -Last'.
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
  [switch]$Now,
  [switch]$Last,
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8

$claudeDir = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $HOME '.claude' }
$registry  = Join-Path $claudeDir 'open-sessions.json'
$closedLog = Join-Path $claudeDir 'closed-sessions.json'
$autoFile  = Join-Path $claudeDir 'claude-sessions\auto.txt'       # 'on' or 'direct'
$seenFile  = Join-Path $claudeDir 'claude-sessions\terminals.txt'  # terminals already offered a restore
$tasksFile = Join-Path $claudeDir 'claude-sessions\tasks.txt'      # folder set with 'sessions tasks'
$tasksDone = Join-Path $claudeDir 'claude-sessions\tasks-done.txt' # sessions already dropped by a finished task
$liveDir   = Join-Path $claudeDir 'sessions'
$uuid = '[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}'
$markOpen   = [string][char]0x25CF   # filled circle
$markClosed = [string][char]0x25CB   # empty circle

# ---------- registry I/O ----------

# The file may be in use for an instant (another session's hook, antivirus)
function Invoke-Retry([scriptblock]$Body) {
  for ($n = 1; ; $n++) {
    try { return & $Body } catch { if ($n -ge 40) { throw }; Start-Sleep -Milliseconds 50 }
  }
}

function Read-Registry($path = $registry) {
  if (-not (Test-Path $path)) { return @() }
  $txt = Invoke-Retry { [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) }
  if ([string]::IsNullOrWhiteSpace($txt)) { return @() }
  # ForEach-Object unrolls the array (PS 5.1 returns JSON arrays as a single object)
  return @($txt | ConvertFrom-Json | ForEach-Object { $_ })
}

function Save-Registry($items, $path = $registry) {
  # One object per line, serialized one by one: PS 5.1 ConvertTo-Json mangles some arrays.
  $rows = foreach ($i in @($items)) {
    if ($i) {
      [pscustomobject]@{ id = $i.id; cwd = $i.cwd; name = $i.name; pinned = [bool]$i.pinned; since = $i.since
        term = $i.term; idle = [bool]$i.idle; gone = $i.gone } |
        ConvertTo-Json -Compress
    }
  }
  $json = "[`n  " + (@($rows) -join ",`n  ") + "`n]`n"
  if (-not (Test-Path $claudeDir)) { New-Item -ItemType Directory -Path $claudeDir | Out-Null }
  $tmp = "$path.tmp"
  [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding $false))
  # Atomic: Move-Item -Force deletes the old file first, so a power cut could lose the list
  Invoke-Retry { if (Test-Path $path) { [IO.File]::Replace($tmp, $path, [NullString]::Value) } else { [IO.File]::Move($tmp, $path) } }
}

function Invoke-Locked([scriptblock]$Body) {
  $mtx = New-Object Threading.Mutex($false, 'Local\claude-sessions-registry')
  [void]$mtx.WaitOne(10000)
  try { & $Body } finally { $mtx.ReleaseMutex(); $mtx.Dispose() }
}

function New-Entry($id, $cwd, $name, [bool]$pinned) {
  [pscustomobject]@{
    id = $id; cwd = $cwd; name = $name; pinned = $pinned; since = (Get-Date).ToString('s')
    term = $null    # Windows Terminal process that hosts it ('pid:starttime'); null = not in a tab
    idle = $false   # reopened as a waiting tab, Claude not started yet
    gone = $null    # when it was first seen missing while its terminal was still alive
  }
}

# Drop a session from the list, remembering it for 'reopen -Last'. Call inside Invoke-Locked.
function Add-Closed($entry) {
  if (-not (Find-Transcript $entry.cwd $entry.id)) { return }   # nothing to resume
  if (-not $entry.name) { $entry.name = Get-TranscriptTitle (Find-Transcript $entry.cwd $entry.id) }
  $rest = @(Read-Registry $closedLog | Where-Object { $_.id -ne $entry.id })
  Save-Registry (@($entry) + $rest | Select-Object -First 25) $closedLog
}

# ---------- terminal detection ----------

# All processes by pid, or an empty table if WMI is unavailable.
function Get-ProcessTable {
  $h = @{}
  try {
    foreach ($p in Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, Name, CreationDate, CommandLine) { $h[[int]$p.ProcessId] = $p }
  } catch { }
  return $h
}

function Get-TermKey([int]$processId) {
  try { return '{0}:{1}' -f $processId, (Get-Process -Id $processId -ErrorAction Stop).StartTime.ToFileTimeUtc() } catch { return $null }
}

# The Windows Terminal process above a given one, as 'pid:starttime' (the start time guards
# against pid reuse). $null when it does not run in a tab (desktop app, remote control...).
function Get-HostTerminal([int]$processId, $table) {
  $p = $table[$processId]
  for ($n = 0; $p -and $n -lt 20; $n++) {
    if ($p.Name -eq 'WindowsTerminal.exe') { return Get-TermKey $p.ProcessId }
    $parent = $table[[int]$p.ParentProcessId]
    if ($parent -and $parent.CreationDate -gt $p.CreationDate) { return $null }   # reused pid
    $p = $parent
  }
  return $null
}

function Test-TermAlive($key) {
  if (-not $key) { return $false }
  return (Get-TermKey ([int]($key -split ':')[0])) -eq $key
}

function Test-ShuttingDown {
  $t = Add-Type -PassThru -Namespace ClaudeSessions -Name Native -MemberDefinition '[DllImport("user32.dll")] public static extern int GetSystemMetrics(int i);'
  return $t::GetSystemMetrics(0x2000) -ne 0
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
      # The same session can run twice: in a tab and in the background (Remote Control,
      # entrypoint 'sdk-cli'). The one in the tab counts.
      if ($h.ContainsKey($j.sessionId) -and $j.entrypoint -like 'sdk*') { continue }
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
# Also keeps track of tabs: a session that has been missing for a while although its terminal
# is still running had its tab closed, so it leaves the list. Call inside Invoke-Locked.
function Sync-Registry($items, $live) {
  $table = Get-ProcessTable
  $byId = [ordered]@{}
  foreach ($i in $items) {
    foreach ($f in 'term', 'idle', 'gone') {   # entries written by v1.0
      if (-not $i.PSObject.Properties[$f]) { $i | Add-Member -NotePropertyName $f -NotePropertyValue $null }
    }
    $byId[$i.id] = $i
  }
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
  foreach ($i in @($byId.Values)) {
    $hostPid = $null
    if ($live.ContainsKey($i.id)) { $hostPid = $live[$i.id].pid; $i.idle = $false }
    elseif ($i.idle) {
      $w = $table.Values | Where-Object { $_.Name -eq 'powershell.exe' -and "$($_.CommandLine)".Contains("claude --resume $($i.id)") } | Select-Object -First 1
      if ($w) { $hostPid = $w.ProcessId }
    }
    if ($hostPid) {
      $i.gone = $null
      # Keep the old value if the terminal is already dead: the session is on its way out too
      $t = Get-HostTerminal $hostPid $table
      if ($t -or (Test-TermAlive $i.term)) { $i.term = $t }
    } elseif (Test-TermAlive $i.term) {
      $now = Get-Date
      if (-not $i.gone) { $i.gone = $now.ToString('s') }   # maybe the terminal is closing right now
      elseif (($now - [datetime]$i.gone).TotalSeconds -ge 10) { Add-Closed $i; $byId.Remove($i.id) }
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

# ---------- tasks in Markdown notes (sessions tasks) ----------

# Session id -> $true if some task that links to it is still open, $false if all are finished.
# $null when the feature is off or the folder is missing (an unplugged drive finishes nothing).
function Get-LinkedTasks {
  if (-not (Test-Path $tasksFile)) { return $null }
  $dir = ([IO.File]::ReadAllText($tasksFile, [Text.Encoding]::UTF8)).Trim()
  if (-not $dir -or -not (Test-Path -LiteralPath $dir -PathType Container)) { return $null }
  $h = @{}
  $files = Get-ChildItem -LiteralPath $dir -Filter *.md -Recurse -File -ErrorAction SilentlyContinue
  if (-not $files) { return $h }
  foreach ($m in $files | Select-String -SimpleMatch 'claude-sessions://open/' -Encoding UTF8) {
    if ($m.Line -notmatch '^[\s>]*(?:[-*+]|\d+[.)])\s+\[(.)\]') { continue }   # not a task
    $open = $Matches[1] -notin 'x', 'X', '-'   # '-' = cancelled
    foreach ($l in [regex]::Matches($m.Line, "claude-sessions://open/($uuid)")) {
      $id = $l.Groups[1].Value.ToLower()
      $h[$id] = $open -or [bool]$h[$id]
    }
  }
  return $h
}

# Drop the sessions whose tasks are all finished. Each one is dropped once: if you reopen it
# later it stays listed, until a new task for it is added and finished. Call inside Invoke-Locked.
function Remove-Finished($items, $live, $tasks) {
  if ($null -eq $tasks) { return $items }
  $old = @(if (Test-Path $tasksDone) { Get-Content $tasksDone })
  $done = @($old | Where-Object { $tasks.ContainsKey($_) -and -not $tasks[$_] })
  $keep = foreach ($i in $items) {
    if ($tasks.ContainsKey($i.id) -and -not $tasks[$i.id] -and $i.id -notin $done -and -not $live.ContainsKey($i.id)) {
      Add-Closed $i
      $done += $i.id
      Write-Host "Task finished, removed from the list: $($i.name)" -ForegroundColor DarkGray
    } else { $i }
  }
  if (($done -join ',') -ne ($old -join ',')) { Set-Content $tasksDone $done }
  return $keep
}

function Update-Registry {
  $live = Get-LiveSessions
  $tasks = Get-LinkedTasks
  $items = Invoke-Locked { $x = @(Remove-Finished (Sync-Registry (Read-Registry) $live) $live $tasks); Save-Registry $x; $x }
  return @{ items = @($items); live = $live; tasks = $tasks }
}

function Show-List($items, $live, $tasks) {
  if (-not $items.Count) { Write-Host 'No sessions registered.'; return }
  $n = 0
  foreach ($i in $items) {
    $n++
    $mark = if ($live.ContainsKey($i.id)) { $markOpen } else { $markClosed }
    $label = if ($i.name) { $i.name } else { '(unnamed)' }
    $task = if ($tasks -and $tasks[$i.id]) { '  [task]' } else { '' }
    Write-Host ('{0,2}. {1} {2}{3}' -f $n, $mark, $label, $task)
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

# ---------- reopening ----------

# One 'wt' call, one tab per session. Each tab runs PowerShell -NoExit so that leaving
# Claude drops you in a shell in that folder, as if you had started it by hand.
function Open-Tabs($entries) {
  $wait = -not $Now -and $entries.Count -gt 1
  $tabs = foreach ($i in $entries) {
    $title = $(if ($i.name) { $i.name } else { $i.id.Substring(0, 8) }) -replace '[";]', "'"
    # '\;' is a literal ';' for wt
    $prompt = if ($wait) { "[void](Read-Host 'Press Enter to resume this session')\; " } else { '' }
    'new-tab --title "{0}" --suppressApplicationTitle -d "{1}" powershell -NoLogo -NoExit -Command {2}claude --resume {3}' -f $title, $i.cwd, $prompt, $i.id
  }
  $window = if ($NewWindow) { 'new' } else { '0' }   # 0 = current (most recently used) window
  $wtArgs = "-w $window " + ($tabs -join ' ; ')
  if ($DryRun) { Write-Host "wt $wtArgs"; return }
  # An unpackaged (portable) terminal brings its own wt.exe; 'wt' would be a different terminal
  $wt = 'wt'; $term = Get-HostTerminal $PID (Get-ProcessTable)
  if ($term) {
    $exe = (Get-Process -Id ([int]($term -split ':')[0])).Path
    if ($exe -and $exe -notlike '*\WindowsApps\*') { $own = Join-Path (Split-Path $exe) 'wt.exe'; if (Test-Path $own) { $wt = $own } }
  }
  if (-not (Get-Command $wt -ErrorAction SilentlyContinue)) { throw 'Windows Terminal (wt.exe) was not found.' }
  Invoke-Locked {
    $ids = @($entries | ForEach-Object { $_.id })
    $items = @(Read-Registry | Where-Object { $_.id -notin $ids -or -not $Last })
    if ($Last) { $items += $entries }
    foreach ($i in $items) { if ($i.id -in $ids) { $i.idle = $true; $i.gone = $null; $i.term = $term } }
    Save-Registry $items
    if ($Last) { Save-Registry @(Read-Registry $closedLog | Where-Object { $_.id -notin $ids }) $closedLog }
  }
  Start-Process $wt -ArgumentList $wtArgs
  $where = if ($NewWindow) { 'a new window' } else { 'this window' }
  Write-Host ('Opening {0} session(s) as new tabs in {1}.' -f $entries.Count, $where)
}

# Bring the tab of a session to the front. $false unless exactly one tab matches its name.
function Show-Tab($name) {
  if (-not $name) { return $false }
  Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
  $ae = [Windows.Automation.AutomationElement]
  $isTab = New-Object Windows.Automation.PropertyCondition $ae::ControlTypeProperty, ([Windows.Automation.ControlType]::TabItem)
  $isWt  = New-Object Windows.Automation.PropertyCondition $ae::ClassNameProperty, 'CASCADIA_HOSTING_WINDOW_CLASS'
  $title = $name -replace '[";]', "'"
  $found = @(foreach ($w in $ae::RootElement.FindAll('Children', $isWt)) {
    foreach ($t in $w.FindAll('Descendants', $isTab)) {
      # Claude Code puts a status symbol and a space before the title
      if ($t.Current.Name -eq $title -or $t.Current.Name -match ('^\S{1,2} ' + [regex]::Escape($title) + '$')) { @{ w = $w; t = $t } }
    }
  })
  if ($found.Count -ne 1) { return $false }
  $found[0].t.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
  $n = Add-Type -PassThru -Namespace ClaudeSessions -Name Win -MemberDefinition '[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h); [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c); [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);'
  $h = [IntPtr]$found[0].w.Current.NativeWindowHandle
  if ($n::IsIconic($h)) { [void]$n::ShowWindow($h, 9) }
  [void]$n::SetForegroundWindow($h)
  return $true
}

# Links run without a console, so messages need a window
function Show-Message($text) {
  if ($Target -notlike 'claude-sessions:*') { Write-Host $text; return }
  Add-Type -AssemblyName System.Windows.Forms
  [void][Windows.Forms.MessageBox]::Show($text, 'claude-sessions')
}

# Yes/no question for links; from a console it only warns and goes on
function Confirm-Message($text) {
  if ($Target -notlike 'claude-sessions:*') { Write-Host $text; return $true }
  Add-Type -AssemblyName System.Windows.Forms
  return [Windows.Forms.MessageBox]::Show("$text`n`nOpen it in a tab?", 'claude-sessions', 'YesNo', 'Question') -eq 'Yes'
}

function Get-TranscriptCwd($path) {
  $m = Select-String -Path $path -Pattern '"cwd":"((?:[^"\\]|\\.)*)"' -List -Encoding UTF8
  if ($m) { return ConvertFrom-JsonString $m.Matches[0].Groups[1].Value }
}

function Select-Entries($entries) {
  Show-List $entries @{}
  $answer = Read-Host 'Numbers to open (Enter = all)'
  if (-not $answer.Trim()) { return $entries }
  $nums = $answer -split '[,\s]+' | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ }
  for ($k = 0; $k -lt $entries.Count; $k++) { if (($k + 1) -in $nums) { $entries[$k] } }
}

# ---------- PowerShell profile (sessions auto) ----------

$profileBlock = @'
# >>> claude-sessions >>>
# Offer to reopen Claude Code sessions in the first tab of a new Windows Terminal.
# Managed by 'sessions auto on|direct|off'.
if ($env:WT_SESSION -and -not $env:CLAUDECODE -and [Environment]::CommandLine -notmatch '\s[-/](c|f|ec|en|noni)' -and (Test-Path '@AUTO@')) {
  $csSeen = @(Get-Content '@SEEN@' -ErrorAction SilentlyContinue)
  foreach ($csTerm in Get-Process WindowsTerminal -ErrorAction SilentlyContinue) {
    if ($csTerm.StartTime -and ('{0}:{1}' -f $csTerm.Id, $csTerm.StartTime.ToFileTimeUtc()) -notin $csSeen) {
      powershell -NoProfile -ExecutionPolicy Bypass -File '@SCRIPT@' auto-restore
      break
    }
  }
  Remove-Variable csSeen, csTerm -ErrorAction SilentlyContinue
}
# <<< claude-sessions <<<
'@

# Add ($add) or remove our block. Bytes are kept as they are (Latin-1 round trip), so the
# encoding of the rest of the profile does not matter.
function Update-Profile([bool]$add) {
  $docs = Split-Path (Split-Path $PROFILE)
  $files = @($PROFILE)
  $core = Join-Path $docs 'PowerShell\Microsoft.PowerShell_profile.ps1'
  if ((Test-Path $core) -or (Get-Command pwsh -ErrorAction SilentlyContinue)) { $files += $core }
  $latin1 = [Text.Encoding]::GetEncoding(28591)
  foreach ($f in $files) {
    $old = if (Test-Path $f) { $latin1.GetString([IO.File]::ReadAllBytes($f)) } else { '' }
    if ($old.Contains([string][char]0)) { Write-Warning "$f is UTF-16: skipped. Save it as UTF-8 and try again."; continue }
    $new = [regex]::Replace($old, '(\r?\n)?# >>> claude-sessions >>>[\s\S]*?# <<< claude-sessions <<<\r?\n?', '')
    if ($add) {
      $q = { param($x) $x -replace "'", "''" }
      $block = $profileBlock.Replace('@AUTO@', (& $q $autoFile)).Replace('@SEEN@', (& $q $seenFile)).Replace('@SCRIPT@', (& $q $PSCommandPath))
      # non-ASCII paths: match the encoding of the file (new files get a UTF-8 BOM)
      if (-not $new) { $new = $latin1.GetString([byte[]](0xEF, 0xBB, 0xBF)) }
      $enc = if ($new.StartsWith($latin1.GetString([byte[]](0xEF, 0xBB, 0xBF)))) { [Text.Encoding]::UTF8 } else { [Text.Encoding]::Default }
      $new += "`r`n" + $latin1.GetString($enc.GetBytes(($block -replace '\r?\n', "`r`n"))) + "`r`n"
    }
    if ($new -ceq $old) { continue }
    if ($old) { Copy-Item $f "$f.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')" }
    else { New-Item -ItemType Directory -Path (Split-Path $f) -Force | Out-Null }
    [IO.File]::WriteAllBytes($f, $latin1.GetBytes($new))
    Write-Host "  updated $f"
  }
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
      $items = Sync-Registry $items (Get-LiveSessions)
      $term = Get-HostTerminal $PID (Get-ProcessTable)   # its live file may not exist yet
      foreach ($i in $items) { if ($i.id -eq $in.session_id) { $i.idle = $false; $i.gone = $null; $i.term = $term } }
      Save-Registry $items
      $closed = @(Read-Registry $closedLog)
      if ($closed | Where-Object { $_.id -eq $in.session_id }) {
        Save-Registry @($closed | Where-Object { $_.id -ne $in.session_id }) $closedLog
      }
    }
  }

  'hook-end' {
    $in = Read-HookInput
    if (-not $in -or -not $in.session_id) { return }
    if ($in.reason -in @('prompt_input_exit', 'clear', 'logout')) {
      Invoke-Locked {
        $items = @(Read-Registry)
        $items | Where-Object { $_.id -eq $in.session_id } | ForEach-Object { Add-Closed $_ }
        Save-Registry @($items | Where-Object { $_.id -ne $in.session_id })
      }
    } else {
      # Tab closed, or the whole terminal? Only time tells. Decide in a detached process so
      # that Claude is not kept waiting.
      Start-Process powershell -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" settle $($in.session_id)"
    }
  }

  'settle' {
    $entry = Read-Registry | Where-Object { $_.id -eq $Target }
    if (-not $entry -or -not $entry.term) { return }
    Start-Sleep 5
    if (-not (Test-TermAlive $entry.term) -or (Test-ShuttingDown)) { return }
    if ((Get-LiveSessions).ContainsKey($Target)) { return }   # resumed meanwhile
    Invoke-Locked {
      $items = @(Read-Registry)
      $e = $items | Where-Object { $_.id -eq $Target -and $_.term -eq $entry.term -and -not $_.idle }
      if ($e) { Add-Closed $e; Save-Registry @($items | Where-Object { $_.id -ne $Target }) }
    }
  }

  'auto-restore' {
    $mode = if (Test-Path $autoFile) { ([IO.File]::ReadAllText($autoFile)).Trim() } else { 'off' }
    if ($mode -notin 'on', 'direct') { return }
    $first = Invoke-Locked {
      $seen = @(if (Test-Path $seenFile) { Get-Content $seenFile })
      $mine = Get-HostTerminal $PID (Get-ProcessTable)
      $all = @(Get-Process WindowsTerminal -ErrorAction SilentlyContinue | ForEach-Object { Get-TermKey $_.Id } | Where-Object { $_ })
      Set-Content $seenFile $all
      $mine -and $mine -notin $seen
    }
    if (-not $first) { return }
    # Never resume sessions as administrator without being asked to
    $me = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
    if ($me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { return }

    # Only sessions whose terminal is gone. If it was closed a moment ago, let them finish.
    for ($n = 0; $n -lt 12; $n++) {
      $r = Update-Registry
      $lost = @($r.items | Where-Object { $_.term -and -not (Test-TermAlive $_.term) -and (Find-Transcript $_.cwd $_.id) })
      if (-not ($lost | Where-Object { $r.live.ContainsKey($_.id) })) { break }
      Start-Sleep -Milliseconds 400
    }
    $lost = @($lost | Where-Object { -not $r.live.ContainsKey($_.id) })
    if (-not $lost.Count) { return }
    if ($mode -eq 'on') {
      foreach ($i in $lost) { Write-Host "  $markClosed $(if ($i.name) { $i.name } else { $i.id })" }
      $answer = (Read-Host "Restore $($lost.Count) Claude session(s)? [Enter = yes, n = no, p = pick]").Trim()
      if ($answer -match '^p') { $lost = @(Select-Entries $lost) }
      elseif ($answer -and $answer -notmatch '^[ys]') { Write-Host "Skipped. 'reopen' opens them later."; return }
    }
    if ($lost.Count) { Open-Tabs $lost }
  }

  'auto' {
    switch ($Target) {
      { $_ -in 'on', 'direct' } {
        New-Item -ItemType Directory -Path (Split-Path $autoFile) -Force | Out-Null
        # Terminals that are already open are not new: do not ask in their next tab
        Set-Content $seenFile @(Get-Process WindowsTerminal -ErrorAction SilentlyContinue | ForEach-Object { Get-TermKey $_.Id })
        Set-Content $autoFile $Target
        Update-Profile $true
        [void](Update-Registry)   # record which terminal hosts each running session
        Write-Host "Auto-restore: $Target. It runs the next time Windows Terminal starts."
      }
      'off' {
        if (Test-Path $autoFile) { Remove-Item $autoFile }
        Update-Profile $false
        Write-Host 'Auto-restore: off.'
      }
      '' { Write-Host "Auto-restore: $(if (Test-Path $autoFile) { (Get-Content $autoFile) } else { 'off' })" }
      default { throw 'Usage: sessions auto [on|direct|off]' }
    }
  }

  'list' {
    $r = Update-Registry
    Show-List $r.items $r.live $r.tasks
  }

  'add' {
    if ($Target -notmatch '^[0-9a-fA-F-]{36}$') { throw 'Usage: sessions add <session-id> [-Name "Topic"]' }
    $t = Find-Transcript $null $Target
    if (-not $t) { throw "No transcript found for $Target under $claudeDir\projects" }
    $cwd = Get-TranscriptCwd $t
    if (-not $cwd) { throw 'The transcript does not record a working directory (cwd).' }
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
    if ($Target) { throw "Unknown argument '$Target'. Usage: reopen [-Pick] [-Last] [-Now] [-NewWindow] [-DryRun]" }
    $r = Update-Registry
    if ($Last) {
      $e = Read-Registry $closedLog | Where-Object { -not $r.live.ContainsKey($_.id) -and (Find-Transcript $_.cwd $_.id) } | Select-Object -First 1
      if (-not $e) { Write-Host 'No recently closed sessions.'; return }
      Open-Tabs @($e)
      return
    }
    $candidates = @()
    foreach ($i in $r.items) {
      if ($r.live.ContainsKey($i.id)) { continue }          # already running
      if ($i.idle -and -not $i.gone -and (Test-TermAlive $i.term)) { continue }   # waiting for Enter in its tab
      if (-not (Find-Transcript $i.cwd $i.id)) { continue }  # transcript deleted
      $candidates += $i
    }
    if (-not $candidates.Count) { Write-Host 'Nothing to reopen: every registered session is already open.'; return }
    if ($Pick) { $candidates = @(Select-Entries $candidates) }
    if ($candidates.Count) { Open-Tabs $candidates }
  }

  'open' {
    # The link can come from anywhere: accept a session id and nothing else
    if ($Target -notmatch "^(?:claude-sessions://open/)?($uuid)/?$") { Show-Message 'Not a valid session link.'; return }
    $id = $Matches[1].ToLower()
    $r = Update-Registry
    $e = $r.items | Where-Object { $_.id -eq $id } | Select-Object -First 1
    $waiting = $e -and $e.idle -and -not $e.gone -and (Test-TermAlive $e.term)
    $live = $r.live[$id]
    if ($live -and -not (Get-HostTerminal $live.pid (Get-ProcessTable))) {
      # Running, but there is no tab to show (started from the phone, another terminal app...)
      if (-not (Confirm-Message "'$($e.name)' is also running outside Windows Terminal, for example from your phone (Remote Control). Do not continue it in both places: the conversation would get mixed up.")) { return }
    } elseif ($live -or $waiting) {
      # A pinned name can differ from the title Claude gives its tab
      $f = Find-Transcript $e.cwd $id
      if (-not (Show-Tab $e.name) -and -not ($f -and (Show-Tab (Get-TranscriptTitle $f)))) { Show-Message "This session is already open:`n$($e.name)" }
      return
    }
    $t = Find-Transcript $(if ($e) { $e.cwd }) $id
    if (-not $t) { Show-Message "The conversation is no longer on this PC:`n$id"; return }
    if (-not $e) { $e = New-Entry $id (Get-TranscriptCwd $t) (Get-TranscriptTitle $t) $false }
    if (-not $e.cwd -or -not (Test-Path -LiteralPath $e.cwd)) { Show-Message "The folder of this session no longer exists:`n$($e.cwd)"; return }
    Open-Tabs @($e)
  }

  'tasks' {
    if (-not $Target) {
      Write-Host "Tasks folder: $(if (Test-Path $tasksFile) { [IO.File]::ReadAllText($tasksFile, [Text.Encoding]::UTF8) } else { 'off' })"
    } elseif ($Target -eq 'off') {
      Remove-Item $tasksFile, $tasksDone -ErrorAction SilentlyContinue
      Write-Host 'Tasks folder: off.'
    } else {
      if (-not (Test-Path -LiteralPath $Target -PathType Container)) { throw "Folder not found: $Target" }
      New-Item -ItemType Directory -Path (Split-Path $tasksFile) -Force | Out-Null
      $dir = (Resolve-Path -LiteralPath $Target).ProviderPath
      [IO.File]::WriteAllText($tasksFile, $dir, (New-Object Text.UTF8Encoding $false))
      Write-Host "Tasks folder: $dir"
    }
  }

  default { throw "Unknown command '$Command'. Use: list, add, remove, reopen, open, tasks, auto." }
}
