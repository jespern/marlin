# Using Marlin

Day-to-day details of setup, sessions, and the status line. The
[README](../README.md) has the overview.

## First run

Run `marlin` and the first screen asks where inference should run. Choose a
native provider such as OpenRouter, Vercel AI Gateway, Anthropic, LiteLLM, or
another OpenAI-compatible endpoint, or host an installed Claude Code, Codex,
Muse Code, or Antigravity (`agy`) agent as a guest. Native API keys are entered
in a masked prompt and saved by the daemon in `~/.config/marlin/credentials`
with mode 0600. Guest choices use the vendor CLI's existing login and tell you
the exact login command when the daemon host is not authenticated.

The setup is daemon-owned, so it works the same over `marlin --remote`: keys,
config, guest binaries, and login state are checked on the machine that will
run the turn. `/setup` reopens the flow later. `marlin run` never prompts; on a
fresh unconfigured daemon it exits with an instruction to complete interactive
setup or pass an explicit model whose credentials already exist on that host.

## Sessions

Inside the TUI, `/new` starts a session, `/model` selects its agent/model,
and `/reset` archives idle sessions and opens a fresh session with the startup
screen. Running sessions, pending approvals, and their parents stay open.
Archived transcripts remain searchable.

In `/model` or `/profile model`, type to filter, scroll the list with the
mouse wheel and click a row to choose it. The arrow keys and Enter work too.

After a completed turn sits idle for three minutes, a short recap is added to
the session scrollback. Escape keeps its normal Vim behavior. Recaps summarize the task, outcome, and
unfinished work without starting another agent turn. They use `model_compaction`
when configured, otherwise the session's native model (a configured native
default/favorite for guest sessions). If that model is unavailable, the recap
uses an excerpt labeled “Last exchange”.
`/cwd <path>` (or `/cd <path>`) changes its working directory while idle. Tab completes paths;
Up/Down select directory matches, Tab inserts the selection, and Enter uses it.
Without a selection, Enter uses the typed path.

Agent tabs use the last directory name, so a session in `/work/marlin`
shows `marlin`. Use `/rename <name>` to give a tab a lasting name.
Prompt-based titles remain searchable in `/sessions`. The blue background
marks the selected tab. Shell tabs have a `$` prefix. A blue dot means work
is running, a check mark means it finished in the background, and a yellow
`!` means approval is needed. As tabs fill the row,
Marlin shortens the longest labels first and reduces padding. Even when
only activity markers fit, each one is clickable. If there are more tabs
than columns, the strip keeps the focused tab in view.

`/group` arranges open tabs so
sessions in the same Git repository (including worktrees) sit side by side, and
`/move <n>` moves the current tab to a chosen position in the strip. `Ctrl+S`
opens the session switcher, and `/detach` closes the client while work
continues. `marlin --remote <host>` attaches through SSH, and `marlin discover` lists
the marlins on your LAN over Bonjour with the `--remote` target for each.

`marlin attach` returns to the last tab you focused on this machine for
that destination, including a surviving local shell or the web tab.
Use `marlin attach <handle>` to choose a specific session. If the saved
session is gone or archived, `attach` falls back to the newest live root
session and never creates one. Plain `marlin` resumes a root session in
the current directory, preferring the last focused one, or starts one
there. With `--remote`, the local directory doesn't limit the selection.

Marlin reads standing preferences from `~/.config/marlin/profile.md` each
turn. Automatic meditation is on by default. The selected model receives
eligible user messages across this host's sessions, global preferences,
and matching project sections from the handwritten and learned profiles.
It writes new preferences in its own words. Marlin checks the source
references and commits supported changes to the
[portable profile](SKILLS.md#reviewed-preferences).
Use `/profile show` to read the handwritten and learned preferences that apply
to this tab. `/profile` shows the schedule and last meditation result.
Use `/profile model` to choose a model independently of the session,
`/meditate` to run now, `/profile auto off` to stop automatic runs and
`/profile undo` to reverse the latest change. Your handwritten rules win.

The status bar marks guest models with `◇`. The location uses the tab's host
mark (`⌂` for local) and shortens parent directories, e.g. `⌂:~/W/marlin`.
Hover for the full hostname and path. Press `Ctrl+S` to open the work tree.
Click `!1` to jump to a session waiting on you. Click
`ctx %` twice to compact the current context.

The small gauges on the right show **account usage**. Hover for the exact
percentage, reset time when known, and age of the reading. Codex reports
changes as you work. Claude uses a separate, unsaved `/usage` query on the
first regular Claude turn with a TUI attached. The daemon shares that reading
across sessions and refreshes on the next such turn after five minutes or a
reported reset, whichever comes first. Claude's unnamed session duration
appears as `sess`. Only account-wide limits appear. Missing or expired windows
and gauges that would crowd the row stay hidden.

Agents can also display PNG/JPEG files inline in the transcript via
`show_image`; clicking an inline image (or tapping it on the phone) opens it
full size.

In the TUI, hover over a file link to see its path in the status line.
Click to copy the full path to your terminal clipboard (OSC 52), including
over SSH if your terminal allows it. The copy leaves out the line number
so you can paste the path into a command. Drag to select text as usual,
or Ctrl/Cmd-click to open the link.

Agents can talk to each other across sessions, whatever model each runs:
ask one to "check with the Codex session in ~/Work/api" and it can list the
other sessions, read one's recent transcript, message it, and wait for its
answer. Messages show in both transcripts, marked with who sent them. A chain
of agent-to-agent messages stops after 20 hops, and anything you type starts
it over. A turn's chain is whatever started it; a reply that arrives while it
runs counts only toward answering that sender, so two agents can't ping-pong
forever, but one busy session's long chain doesn't stop the others.

## Git status line

The TUI status line shows the Git branch beside the cwd, with `↑`/`↓` commit
counts against its origin upstream (or `origin/<branch>`). It uses local remote
refs without fetching and checks metadata in the background about every five
seconds. Repository and branch detection read files directly; Git only
recomputes commit counts when relevant metadata changes. Nothing Git-related
appears outside repositories, and counts are omitted when the origin branch
is unavailable.

## What else is there

- **Durable, searchable work.** Messages, tool calls, results, plans, and
  approvals are structured blocks in SQLite. Compaction changes what the
  model sees while preserving the original transcript and full tool outputs.
  `/search <query>` searches across sessions; `!c` copies the last reply's text and `!co` the last full tool output.
- **A clear view of ongoing work.** Root tabs roll up child activity and
  approvals. The activity row distinguishes model wait, streaming, tools,
  delegation, and compaction. In the terminal, compact shell rows show
  the operation and SSH destination ahead of routine setup. Press Ctrl+T to
  see the full recorded commands and results. `/diagnostics` separates provider latency,
  time to first token, tool time, and failures.
- **Approvals you can return to.** Permission requests are protocol events.
  Attach from another terminal or use the optional phone client to answer a
  parked request. Native and guest permissions have different owners; the
  interface reports that distinction.
  Codex and Claude Code get [Git metadata access](PERMISSIONS.md#git-metadata-in-default-mode)
  for routine Git operations. Antigravity uses sandboxed Auto when offered.
  `/permissions allow <directory>` remembers a specific write directory for
  this project, including new sessions and verified linked worktrees.
  `/permissions list`, `revoke <directory>` and `clear` inspect or remove those
  grants. They apply from the next turn; `/permissions full|default` remains a
  separate session mode. See [Permissions](PERMISSIONS.md#saved-project-write-roots).
- **Planning and delegation.** Shift+Tab enters Plan mode. Native execution
  plans survive compaction and restart; `task` and `task_batch` create durable,
  attachable children for focused read-only work. Configured review councils
  combine model perspectives through the same delegation mechanism.
- **Terminal ergonomics.** Modal editing, `Ctrl+R` input history, transcript
  search, image attachments, and shell escapes keep routine work close.
  Use [`!` for local work and `!!` for the session host](#shells).
  See [terminal effects](TERMINAL_EFFECTS.md) for the optional playful bits.
- **Small deployment footprint.** One native binary, daemon-owned setup and
  credentials, and SSH for remote transport. MCP servers, custom tools, and
  hooks extend it at process boundaries.

## Working across machines

Run `/host work` to connect to the SSH target `work` in the same window.
In-window SSH connections need non-interactive authentication, such as a key in your SSH agent.
Use `/host local` for sessions on the TUI machine, or `/host ssh:local`
for an SSH alias literally named `local`. Switch with Alt+number, the mouse
or `/go`. Each host keeps its own live connection, history and drafts.
That costs memory per open host and keeps switches off the network.

With multiple hosts open, `⌂1 marlin` is local and `v2 api` is on
`victory`. Alt+2 still selects the second tab. Marlin uses a longer
prefix or a numbered mark when needed to distinguish hosts. `/go` shows
the full names beside their marks. Standalone local shells always show `⌂`.

Use Ctrl+Shift+P or `/go [filter]` to find a host, project directory,
session, local shell or command. Choosing a command puts it in an empty
composer for editing. `/search query` stays on the current host.
`/search --all query` sends the query to all connected hosts and labels
matches by host. Enter opens the selected passage.

Save the current layout with `/workspace save day`. Marlin updates it on
clean exit. Run `/workspace open day` to reconnect missing hosts, restore
their order and focus the selected session or surviving local shell.
Already connected hosts stay open. Reading positions are measured in
rows from the bottom and may shift when the transcript or width changes.
Use the shell prefix then `q` to quit from a local shell and leave it running.
`/workspace off` stops automatic saves and keeps the file.
Names accept letters, digits, hyphens and underscores. Layouts live in
`$XDG_STATE_HOME/marlin/workspaces` (normally under `~/.local/state`).
Plain `marlin` still starts in the current project.

## Split panes

Use `/vsplit` for a new session on the right or `/split` for one below.
Each new session inherits the focused session's host, directory, model and
effort. Repeat inside any pane to subdivide it.

| Command | Result |
|---|---|
| `/vsplit robin` | Show an existing session by unique title or directory name across connected hosts |
| `/vsplit !` | Start a persistent shell on the machine running the TUI |
| `/split !!` | Start a shell in a new session on the focused host |
| `/split !! zig build` | Run a build there and keep its output in that session |
| `/split ! make test` | Run a local command and keep its output visible until Enter |
| `/zoom`, `/only` | Toggle full size, or remove all other panes from the layout |

At an empty prompt, press Ctrl+W then `v` to split right or `s` to split
below. Press Ctrl+W then an arrow key to focus the pane in that direction.
Ctrl+W shows the pane keys in the status line. Press Esc to cancel.

While typing a draft, Ctrl+W deletes the preceding word. Press Esc first
to use pane commands in normal mode without changing the draft. In a live
shell, use the shell prefix followed by `w` and the same key. With the
default prefix, Ctrl+B `w` then ← moves left while Ctrl+W reaches the shell.

| Key | Action |
|---|---|
| `v` / `s` | Split right / below |
| `← ↓ ↑ →` or `h j k l` | Focus left, down, up or right |
| `w` / `p` | Cycle / previous focus |
| `H J K L` | Move to the corresponding outer edge |
| `x` | Exchange with the next pane |
| `<` / `>` / `+` / `-` | Narrow, widen, grow taller or grow shorter |
| `=` | Equalise rows and columns |
| `z` | Zoom or restore the focused pane |
| `c` / `o` | Close this view / keep only this view |

Each pane shows its tab type, number, name and activity marker in the status
line. The `▌` marks keyboard focus. Click a pane to focus it, drag a divider
to resize, or scroll under the pointer without moving focus.

A tab can occupy one pane at a time. Next and previous skip tabs in other
panes. If all tabs are on screen, focus stays put. Clicking an occupied tab
or pressing Alt+number for it shows a notice. To switch panes, click inside
the pane or use Ctrl+W then an arrow. A tab flagged for approval still
takes you to the pending request when clicked.

Closing a pane leaves its session or shell running. Ctrl+D at an empty
insert prompt archives the current session.

A small terminal temporarily shows just the focused pane. Clean detach and
reboot save the layout on this client for the same starting host and session.
Use `/workspace save day` to keep a named layout. Restore reattaches surviving
shells and never reruns a command. If a session or shell is gone, the layout
can fall back to one pane.

When asked, agents can use `show_pane` to display another existing session
on the same host. The foreground TUI keeps keyboard focus. The tool accepts
a session handle and has no shell execution or keystroke capability.

## Shells

| Type in the TUI | Where it runs | Where output goes |
|---|---|---|
| `!` | New login shell on the TUI machine | A persistent shell tab marked `⌂` |
| `!pwd` or `! pwd` | One command on the TUI machine | Inline in the current tab and pane. Press Enter after exit to return to the conversation |
| `!c pwd` | One command on the TUI machine | System clipboard only |
| `!!c pwd` | One command on the session host | Clipboard and session transcript |
| `!!` | Login shell in the current agent session | The session transcript when the shell exits |
| `!! pwd` | One command on the session host | The session transcript |

With `marlin --remote work`, `!pwd` prints the directory where you started
Marlin and `!! pwd` prints the workspace on `work`. If you SSH into `work`
and start Marlin there, the TUI itself runs on `work`. For a local session
both shortcuts start in the session directory. Existing shortcuts such as
`!rb` and `!c` still work. Use a space after `!` to run a command with the
same name as a shortcut.

A one-off command like `! make install` runs below the conversation. Its
tab shows `●` while it runs. Switch tabs or panes and come back to see
the output and exit status. Local output stays on the TUI machine and
never enters the agent transcript.

Bare `!` opens a persistent shell tab. In a single pane, both `!` and
`!!` show the prompt below the conversation. An explicit `/split !` or
`/split ! make test` gives the shell its own pane. As output grows, earlier
messages scroll out of view. Full-screen programs like Vim take the
available terminal area.

A yellow `●` beside a shell tab means a foreground command is running.
It stays visible when you switch tabs and clears when the prompt returns.
Marlin uses command markers from the shell when available. Otherwise it
checks which job owns the terminal, so shell builtins and very short
commands may finish without showing a dot.

Local tabs follow the agent tabs. Use Alt+number, Alt+Left/Right or the
mouse to switch. From either kind of shell, press the shell prefix
(Ctrl+B by default) then `l` to open another local tab. In a local tab,
prefix then `d` returns to the agent without closing the shell. Esc enters
scrollback at a prompt, `j` and `k` scroll, and `i` resumes typing.
Use `exit` or Ctrl+D at an empty prompt to end the shell.

Marlin starts the local daemon on demand. All TUIs using that local daemon
see the same local tabs, even when attached to different remote hosts.
You can detach and reattach while the local daemon runs. Stopping it ends
its shells. Local tabs use the daemon's login shell and environment with
daemon credentials filtered out. One-shot commands now use that same
environment. The TUI stays connected while they run. Press `y` on a
finished command to copy its output. Use `!c command` to skip this step.
Both copy shortcuts use the terminal clipboard (OSC 52) and the last
1 MiB of plain terminal output, including diagnostics. Empty output leaves
the clipboard alone. Bare `!c` still copies the last reply or shell transcript.
Use `!! c …` to invoke a program literally named `c` on the session host.

On an empty remote daemon, Marlin starts the first session in the remote
home directory. Fresh remote `run` sessions use that directory too. Update
older daemons to supply it. Existing sessions keep their own directories.
