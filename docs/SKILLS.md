# Skills, plugins, and project instructions

## Skills

Marlin supports [Agent Skills](https://agentskills.io/specification): a directory
containing `SKILL.md` with YAML `name` and `description`, Markdown instructions,
and optional `scripts/`, `references/`, and `assets/`. For example:

```text
.agents/skills/code-review/SKILL.md
```

```markdown
---
name: code-review
description: Review code changes for correctness and missing tests.
---
Read the diff and check the affected callers.
See references/checklist.md for the review checklist.
```

Skills are discovered in this order (the first matching name wins):

1. `<cwd>/.marlin/skills/`
2. `<cwd>/.agents/skills/`
3. The configured `[skills].directories`, which default to
   `~/.config/marlin/skills/` (or `$XDG_CONFIG_HOME/marlin/skills/`) and
   `~/.agents/skills/`.

Project skills are refreshed for each native turn and slash invocation,
including after `/cwd` changes; discovery is relative to the exact session cwd,
not its ancestors. User skills are indexed at daemon startup; `/mcp reload`
refreshes them. Custom `[skills].directories` replace the user defaults.
Symlinked skill directories work. Legacy flat `.md` skills directly in a
skills root remain supported. Bundled reference documents are not indexed as
separate skills. Invalid files and shadowed names are reported in daemon logs.

Native agents see only the catalog until they call the `skill` tool. Activation
provides instructions, metadata, and the absolute resource directory; resources
are read or executed through the regular tools as needed. YAML supports quoted,
literal and folded strings and nested metadata. Optional `license`,
`compatibility`, `metadata`, and `allowed-tools` fields are preserved;
`allowed-tools` is advisory and does not change Marlin's permission checks.

For explicit invocation, type `/skill-name` or `/skill-name <arguments>`. Marlin
sends the full instructions to the agent, substituting `$ARGUMENTS`,
`$ARGUMENTS[N]`, and `$N`. Positional arguments are zero-based and support
quoting; arguments are appended when there are no placeholders. Unknown skills
return an error. The transcript shows your slash command, while the rendered
instructions remain in model context. Marlin commands take precedence when
names overlap. Guest agents receive explicitly invoked Marlin skills through
the same path; automatic discovery and activation during guest turns are
handled by the guest harness. Client-specific frontmatter execution settings
and dynamic shell templates are not implemented by Marlin.

## Plugins

Claude Code plugin marketplaces can also be installed directly. Plugins may
carry skills and MCP servers (see docs/CONFIGURATION.md); hooks, agents, and
commands are refused:

```text
/plugin marketplace add miradorlabs/agent-plugins
/plugin install mirador@miradorlabs
/mirador:submit-pr <optional PR title>
```

Use `/plugin list`, `/plugin marketplace update miradorlabs`, and
`/plugin uninstall mirador@miradorlabs` to manage installations. Uninstall a
marketplace's plugins before `/plugin marketplace remove miradorlabs`. The same
commands work from the terminal as `marlin plugin ...`. GitHub `owner/repo`,
HTTPS/SSH Git URLs, and local Git repositories are accepted; private GitHub
repositories clone through `gh` when available or fall back to your existing
Git credentials. For local paths containing spaces, use the terminal command
with a quoted argument.

Type `/` or a prefix such as `/mirador:` to see installed skills and their
descriptions. Use arrow keys to select and Tab to complete, then add arguments
and press Enter. Completion refreshes after plugin changes and `/cwd` changes.

Plugins are supported with `.claude-plugin/plugin.json`, a standard `skills/`
directory, and local (stdio) or Streamable HTTP MCP servers (`.mcp.json` or
`mcpServers` in `plugin.json`), sourced by a relative path inside the
marketplace repository. Hooks, LSP servers, agents, legacy commands, custom
component paths, SSE/WebSocket/bundled MCP servers, and external plugin sources
are rejected explicitly. Skill instructions still use the current harness's
tools and permissions; importing a plugin does not implement Claude-specific
execution features.

Installations are Marlin-specific and take effect on the next native turn or
explicit skill invocation, without `/mcp reload`. Installed skills use
`plugin-name:skill-name`; installing the same plugin name from two marketplaces
is rejected. Updates validate installed plugins before atomically switching
snapshots. Existing turns keep their previous instructions and resource paths.
Snapshots are stored under the Marlin config directory's `plugins/` folder and
are retained after update/uninstall so those paths remain usable; automatic
cache cleanup is not yet implemented.

## Project instructions and user profile

Native agents automatically read project instructions before the first turn
and again on each subsequent turn, including after `/cwd` changes. Marlin uses
the first nonempty readable file in the session cwd in this order:
`MARLIN.md`, `AGENTS.md`, `AGENT.md`.

Standing user preferences in `~/.config/marlin/profile.md` (or
`$XDG_CONFIG_HOME/marlin/profile.md`) are read fresh on every turn and injected
into native, Codex, Claude Code and Antigravity turns. Muse does not yet
use this profile. `## project: <names>` sections
apply only when a path component of the session's directory matches one of the
listed names.

### Reviewed preferences

Use `/meditate` or `/profile reflect` for one run. The default model is
`claudecode/claude-opus-5-5` with the daemon host's Claude Code login.
`/profile model` opens the same searchable catalog as `/model`. Its choice
applies across the host and leaves the current session model alone.
Runs count against the selected provider's usage or API bill. Marlin
never switches providers on failure.

Native providers get a single request without tools. Claude Code, Codex,
Muse and Antigravity run outside the project without a Marlin tool bridge.
Muse reads the prompt from a private temporary file removed after the run.
The selected provider's own logging and retention settings apply.

**What leaves this host** is a batch of eligible user messages and project
directory names across sessions, including sessions that used other
providers. The meditation model also gets the global sections of your
handwritten and learned profiles and the sections matching projects in
that batch. This adds to the model's input usage. Keep credentials out
of both profiles. Marlin excludes assistant replies, tool results and
attachments. It skips messages from other agents, child sessions, skill
expansions, synthetic context, shell and slash commands, multiline input,
messages over 2,048 bytes and some common credential patterns. These filters
cannot identify every secret. Use `/profile auto off` and manual review on
sensitive hosts.

The model writes short, project-specific preferences in its own words.
For example, repeated corrections about status colors might yield “Reserve
red for errors in the status bar.” A suggestion needs a standing directive
or evidence from at least two separate turns in the same project. Marlin
checks the message references, derives the project from those messages,
and limits each rule to one line of at most 320 UTF-8 bytes. The model
judges the meaning of the evidence and can misinterpret it.

Marlin automatically commits supported rules and uses them on subsequent
matching turns. A correction can replace an exact earlier rule from the
same project. Handwritten rules take precedence and meditation never
edits them. Use `/profile why` to see source references, `/profile history`
to check the commits, and `/profile undo` to reverse the latest change.

The index starts when indexing is first enabled and does not import older
transcripts. If the previous fixed-list version processed messages without
creating a profile repository, the first successful discovery pass can
reconsider up to 100 previously indexed messages within the usual batch
limits. This happens once and does not trigger an extra model call.

Automatic runs are on by default. An explicit `/profile auto off` survives
upgrades. Use `/profile auto on` to resume. At an idle turn boundary Marlin
checks for 50 new inputs or an oldest unprocessed input aged 24 hours. No timer wakes an
idle daemon. One worker reviews up to 100 inputs or 48 KiB of message
text per pass. The status bar animates `z`, `zZ`, `zZz` while it runs.
When the model returns no suggestions, Marlin asks for a brief reason in
the same response. If supplied, it appears in the result and in `/profile`
without being added to the learned rules. A successful pass consumes its
batch, including skipped and inconclusive messages. Messages arriving
during a pass remain available for the next one. Failed model calls preserve
the batch for retry. Automatic retries wait at least an hour and another
idle turn boundary.

| Command | Effect |
|---|---|
| `/profile` | Show the host's model, schedule, repository and last result. |
| `/profile show` | Read the handwritten and active learned rules for this session's directory, including global rules. Works before the first Git commit and makes no model call. |
| `/profile model [provider/id]` | Open the meditation model picker or set a guest or native model directly. |
| `/profile every 50 24` | Set the trigger count (1–100 messages) and age (1–720 hours). |
| `/profile auto off` | Disable automatic calls and interrupt an active meditation. |
| `/profile why [text]` | Find local evidence by rule text, including historical changes. |
| `/profile history` | Show the last 20 local Git commits. |
| `/profile undo` | Reverse the latest Marlin preference commit, including a whole meditation, in a new commit. |
| `/profile off` | Pause meditation and stop injecting learned rules. Preserve local evidence and settings. |
| `/profile on` | Load the committed profile from a clean main branch and resume the configured schedule. |

Manual review is optional. Before meditation processes a directive such
as `Always use the fixture tests.`, `/profile pending` lists up to 20
candidates beginning with “Always”, “Never”, “I prefer” or “From now on”.
`/profile review` previews the top candidate without a model call.
`/profile accept` commits its exact wording. `/profile reject` dismisses
that wording in this project. A stale preview must be reviewed again.

Scope comes from the session's directory when the message was recorded.
Matching uses the directory's final component (up to 128 ASCII letters,
digits, dots, underscores or hyphens). Just like handwritten project
sections, the approved rule applies anywhere that component occurs.
Check for shared names like `src` before accepting.

The first change creates a private local Git repository at
`~/.config/marlin/brain` (respects `XDG_CONFIG_HOME`). Only the learned
`profile.md` is tracked. Rejected suggestions, evidence links and session
metadata stay local. Keep this repo private. Undo preserves the old text
in history. Marlin never syncs it. To move it, clone your trusted repo
into that location on the new host, inspect main, then run `/profile on`.
Use the same command after committing edits by hand or pulling updates.
Keep main checked out with only `profile.md` tracked (48 KiB maximum).

Marlin publishes a local `brain-active.md` alongside the handwritten file.
It reads that snapshot on each turn without invoking Git. The handwritten
file wins if rules conflict. Off leaves indexing and review available.
An acceptance while off stays inactive until you turn it back on.
