# claude-sessions

Keep track of the [Claude Code](https://claude.com/claude-code) sessions you have open and
**reopen all of them after a reboot**: one Windows Terminal tab per session, titled with the
session name and started in its folder.

If you work with many sessions at once (one per topic), restarting the PC usually means
writing down `cd <folder>` + `claude --resume <id>` for each one and typing them back. This
does that bookkeeping for you.

```
PS> sessions
 1. ● Refactor the billing API
       C:\Repo\billing  0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0
 2. ○ Fix flaky CI tests
       C:\Repo\webapp  9a8b7c6d-5e4f-4321-8765-0fedcba98765

● open now   ○ closed ('reopen' opens these)

PS> reopen
Opening 1 session(s) as new tabs in this window.
```

Or let it work like a browser: with `sessions auto on`, the first tab of a new Windows
Terminal offers to restore everything you had open.

Windows only (PowerShell 5.1+ and Windows Terminal). No admin rights, no dependencies.

## Commands

Available in PowerShell, cmd and Git Bash.

| Command | What it does |
|---|---|
| `sessions` | List registered sessions (● open now, ○ closed) |
| `reopen` | Open every closed session as a new tab in the current Windows Terminal window |
| `reopen -Pick` | Ask which ones to open (`1 3 5`, Enter = all) |
| `reopen -NewWindow` | Open them in a new window instead |
| `reopen -Now` | Start Claude in every tab right away instead of waiting for Enter |
| `reopen -Last` | Reopen the last session you closed; repeat it for the one before (like Ctrl+Shift+T) |
| `sessions auto on` | Ask to restore when Windows Terminal starts (`direct` = without asking, `off` = disable) |
| `reopen -DryRun` | Print the `wt` command without running it |
| `sessions tasks <folder>` | Follow the tasks in your Markdown notes that link to sessions (`off` = disable); see below |
| `sessions open <id>` | Open one session, or bring its tab to the front if it is already open |
| `sessions add <id> [-Name "Topic"]` | Register an older session (its folder is read from the transcript) |
| `sessions remove <n\|id>` | Drop a session from the list (`n` = number shown by `sessions`) |

When several sessions are opened, each tab waits for you to press Enter before it starts
Claude, so ten tabs do not mean ten Claude processes at once.

Each tab runs `powershell -NoExit -Command claude --resume <id>`, so when you leave Claude
you get a shell in that folder, just as if you had started it by hand. Sessions that are
already running are never opened twice.

**Names.** A tab is titled with the session's name: whatever you set with `/rename`
inside Claude Code, or otherwise the title Claude generates. A name given with
`sessions add -Name` stays until you `/rename` the session.

**Restore on start** (`sessions auto on`, off by default). It adds a marked block to your
PowerShell profile (a backup is written first). In the first tab of each new Windows Terminal
it lists the sessions that were in tabs when the previous one went away:
Enter restores them, `n` skips them (they are offered again next time), `p` lets you pick.
Older entries that were not open in a tab are left out; `reopen` still opens those. It never
runs in a terminal started as administrator. Your default Windows Terminal profile must be
PowerShell. If you also enable Windows Terminal's own "restore window layout", you may get
duplicate tabs.

**Tasks in your notes** (`sessions tasks <folder>`, off by default). Keep the follow-up of a
session in your to-do list, for example an Obsidian vault, as a Markdown task with a link:

```markdown
- [ ] Billing API: write the migration [▶ Resume](claude-sessions://open/0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0)
```

- Clicking the link opens that session in a tab, or brings its tab to the front. If it is
  running without a tab (for example, started from your phone with Remote Control), it asks
  before opening it here too.
- `sessions` marks the sessions that have an open task with `[task]`.
- When every task that links to a session is finished (`[x]`) or cancelled (`[-]`), the next
  `sessions` or `reopen` drops it from the list, unless it is running. The conversation is
  not deleted, and `reopen -Last` or the link still open it.

The notes are only read, never changed.

**Older sessions.** `claude --resume` without an id shows a searchable picker; a session
you resume is registered automatically.

## Install

### From a clone (recommended: read it before you run it)

```powershell
git clone https://github.com/brucergb/claude-sessions.git
cd claude-sessions
# review install.ps1 and claude-sessions.ps1, then:
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

Open a new terminal afterwards. To update: `git pull`, then run `install.ps1` again (it is
idempotent: it replaces the script and keeps a single copy of each hook).

### One line, pinned to a release

Only do this if you trust the repository at that tag; prefer the clone above.

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/brucergb/claude-sessions/v1.2.1/install.ps1))) -Ref v1.2.1
```

### What the installer changes

Everything lives under your user profile; it touches nothing else.

| Item | Where |
|---|---|
| Script | `~/.claude/claude-sessions/claude-sessions.ps1` |
| Commands `sessions`, `reopen` (+ `.cmd`) | `~/.local/bin` (`-BinDir` to change), which is added to your **user** PATH if missing (`-SkipPath` to skip) |
| Two hooks (`SessionStart`, `SessionEnd`) | `~/.claude/settings.json`, merged with your existing settings and hooks; a timestamped backup `settings.json.bak-<date>` is written first |
| `claude-sessions://` links | `HKCU\Software\Classes\claude-sessions` (`-SkipLinks` to skip). They accept a session id and nothing else |
| Session list | `~/.claude/open-sessions.json`, `closed-sessions.json` (created on first use) |
| Only with `sessions auto on` | A marked block in your PowerShell profile; `sessions auto off` or uninstalling removes it |

`~` is `$env:CLAUDE_CONFIG_DIR` instead of `~/.claude` if you have that set.

### Keep conversations for longer

Claude Code **deletes conversations that have not been used for 30 days**, even if they are
listed here (the list only stores their id). To keep them for a year, add this to
`~/.claude/settings.json`:

```json
"cleanupPeriodDays": 365
```

The installer reminds you if it is not set, but does not change it.

### Uninstall

```powershell
powershell -ExecutionPolicy Bypass -File .\install.ps1 -Uninstall          # keeps the session list
powershell -ExecutionPolicy Bypass -File .\install.ps1 -Uninstall -Purge   # deletes it too
```

Only the hooks, shims and files it created are removed; a backup of `settings.json` is
written first.

## How it works

- **SessionStart hook:** when a session starts (new, `--resume` or after `/clear`), it is
  added to `open-sessions.json`.
- **SessionEnd hook:** the session is removed when you leave on purpose (`/exit`, Ctrl+D,
  `/clear`, logout) or close just its tab. Closing the whole terminal, a shutdown or a reboot
  keeps it. To tell them apart, a detached check looks 5 seconds later whether the Windows
  Terminal process that hosted the tab is still running. All windows share one process, so
  closing one of several windows counts as closing its tabs.
- Removed sessions go to `~/.claude/closed-sessions.json` (last 25) for `reopen -Last`.
- **Waiting tabs** have no hook, so closing one is noticed by later commands or session
  starts. If nothing runs in between, that tab may be offered once more.
- **Claude Code's own live registry:** Claude Code keeps `~/.claude/sessions/<pid>.json`
  for every running session (id, folder, name). Each command merges it, so sessions that
  were already running before you installed this are picked up too. It is not enough on its
  own because each session deletes its file when it exits.
- Names of closed sessions come from their transcript
  (`~/.claude/projects/<folder>/<id>.jsonl`: the last `custom-title`, otherwise `ai-title`).

Reboots lose nothing on Claude's side: transcripts are written as the conversation goes
(but see [Keep conversations for longer](#keep-conversations-for-longer)).
Only whatever was *running* at that moment (a build, an install) is interrupted.

## Troubleshooting

- **A tab closes or shows an error:** the session was deleted or its folder moved. Run
  `sessions remove <n>` and resume it with `claude --resume`.
- **A session you closed is still listed:** it was not running in a Windows Terminal tab, or
  it was closed before the hooks existed. Run `sessions remove <n>`.
- **`sessions` is not recognised:** open a new terminal (PATH changes apply to new ones),
  or check that `~/.local/bin` is on your PATH.
- **Garbled `●` characters:** your console font lacks them; it is cosmetic.

## License

[MIT](LICENSE)
