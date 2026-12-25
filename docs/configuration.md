# Configuration

Every setting, key and color. The [README](../README.md) carries the summary.

Ziggity loads its defaults, then reads (each overriding the previous):

1. the path in `ZIGGITY_CONFIG`
2. `<repo>/.git/ziggity.ini`

There is **no** auto loaded global file (no `~/.config/ziggity/`, no XDG
path). To apply settings everywhere, point `ZIGGITY_CONFIG` at a file from
your shell profile, e.g.
`export ZIGGITY_CONFIG="$HOME/.config/ziggity/config.ini"`, and a repo's
`.git/ziggity.ini` overrides those per repo. Without any file, settings fall
back to per repo auto detection (notably the editor).

## Per repo config

A repo's own settings go in `ziggity.ini` inside its git directory:
`<repo>/.git/ziggity.ini`. The file is never read from the working tree.

Some settings are shell commands: `command.<key>` binds any key to one, and
`ai.command` and `editor_command` are run as typed. A file in the working tree
arrives with any clone or checked out branch, so reading the config there would
let whoever wrote a repository choose the commands run by whoever opens it.
Nothing git transfers can put a file in the git directory, so the file there is
always your own, exactly like the repo's `config` and hooks.

- All worktrees of a repository share the one file in the main `.git`
  directory. A submodule has its own, in its own git directory.
  `git rev-parse --git-common-dir` prints the directory if you are not sure.
- Switching to another repository from inside ziggity (the recent repositories
  list, entering or leaving a submodule) loads that repository's file on top of
  your `ZIGGITY_CONFIG`, or the latter alone if it has none, so one
  repository's settings never follow you into the next. Moving between
  worktrees of one repository keeps the config as it is.
- A relative `ai.commit.instructions` or `ai.pr.instructions` path in it
  resolves against that directory, as in any config file: `./pr.md` is
  `.git/pr.md`, and `../docs/pr.md` is `docs/pr.md` in the main working tree.
- A `.ziggity.ini` in the working tree, where this file used to live, is not
  read. ziggity points it out once at startup while it is still there. To keep
  its settings, move it: `mv .ziggity.ini .git/ziggity.ini`.

## All settings (annotated `.ini`)

```ini
side_panel_width_percent = 34
# Panel orientation on small terminals. `auto` (default) stacks the side panels
# above the main panel when the terminal is narrow and tall (phone-like: width
# <= 84 and height >= 46), and keeps them side by side otherwise; `always` forces
# the stacked layout (handy for a short, narrow terminal like Termux), `never`
# keeps them side by side. In the stacked layout side_panel_width_percent sets
# the side section's share of the height instead of the width.
portrait_mode = auto               # auto (default) | always | never
diff_context = 3

# The commit summary character count (shown in the commit and reword dialog)
# turns red once it goes over this many characters; below it, it stays
# yellow. Default 50 (the git subject length convention). Set to 0 to disable
# the red threshold so the count always stays yellow.
commit_summary_limit = 50

# Column of the soft vertical guide drawn in the commit and reword message
# body, marking the git body wrap width. Default 72. Set to 0 to disable it.
commit_body_guide = 72

# Color the Conventional Commits prefix (`type(scope)!:`) in the commit
# list: type in accent, scope muted, breaking `!` in red. Default on.
highlight_conventional_commits = true

# In a removed line and the added line that replaces it, give just the words
# that changed a stronger background, on top of the line color. Default on;
# false colors whole lines only.
highlight_word_diff = true

# Wrap long lines in the diff panels to the panel width instead of cutting them
# off at the right edge. This is how ziggity starts; `ctrl+w` still switches it
# for the session. Default off, where `H` and `L` pan across a long line.
wrap_diff = false

# Run the repo's prepare-commit-msg hook when the commit dialog opens and
# prefill the message from its output (e.g. a ticket prefix derived from the
# branch), matching an interactive commit. Default on; false skips the hook.
prepare_commit_msg_hook = true

# When amending (`A` in the Files panel), open the commit message editor
# prefilled with the last commit's message so you can reword it while folding in
# the staged changes. Off by default, which keeps the classic amend that reuses
# the message untouched (after a confirmation). To just reword a commit without
# amending, use `r` on the Commits tab.
reword_on_amend = false

# AI-assisted commit and PR authoring, grouped under the `ai.*` namespace.
# `ai.command` is a shell command that reads a prompt on stdin and prints a
# completion on stdout. ziggity treats it as a black box, so the provider,
# model, key, or subscription all live in that tool, never in ziggity. AI
# features (the ctrl+g shortcut in the commit dialog, and the auto flags below)
# appear only when this is set. Examples:
#   ai.command = pi -p                     # earendil pi; ChatGPT Plus/Claude Pro/Copilot via `pi-ai login`
#   ai.command = llm                       # Simon Willison's llm (API keys / local)
#   ai.command = ollama run qwen2.5-coder  # local, free
ai.command =
# Start generating automatically when the commit dialog opens (only affects
# automatic start; ctrl+g manual generation is always available when configured).
ai.commit.auto_title = false
ai.commit.auto_description = false
# Include ziggity's built-in commit-style guidance in the AI prompts. For the
# subject: imperative mood, no trailing period, and following the conventions in
# your recent commits. For the body: don't restate the subject, and explain the
# motivation rather than the diff. On by default. Set false to hand style
# entirely to an instructions file (below) or the model. Either way the output
# format and the commit_summary_limit / commit_body_guide lengths still apply.
ai.commit.style_defaults = true
#
# Extra, free-form instructions (style, tone, Conventional Commits, ticket refs,
# what to emphasize) live in a separate Markdown file, not here, so this file
# stays small. It is opt-in: UNSET LOADS NOTHING. Set this to the file's path to
# enable it. A relative path resolves against the directory of THIS config file
# (so `./commit-instructions.md` means "next to this .ini", whether it is the
# repo's .git/ziggity.ini or a global ZIGGITY_CONFIG); an absolute path is used
# as-is. There is no hidden search of other locations.
ai.commit.instructions =            # e.g. ./commit-instructions.md
# The file is injected into the AI prompt AFTER the built-in rules, so it takes
# precedence over the soft style defaults above (but never over the output format
# or the length limits). Use optional "# Title" and "# Body" section headings to
# aim guidance at just the subject or just the body; text with no heading applies
# to both. Widths belong in commit_summary_limit / commit_body_guide, not the file
# (the body is re-wrapped to commit_body_guide regardless). Example file:
#
#   Use Conventional Commits (feat/fix/docs/refactor/chore) with an optional scope.
#
#   # Title
#   Keep it under 60 characters. Present tense is fine.
#
#   # Body
#   Explain why the change was made. Put "Fixes #123" on its own line at the end.
#
# For a machine-wide instructions file, keep it beside a global ZIGGITY_CONFIG
# and use a relative path (resolved next to that config), or give an absolute
# path:
#   ai.commit.instructions = ./commit-instructions.md    # next to the global .ini
#   ai.commit.instructions = /home/you/.config/ziggity/commit-instructions.md
#
# An instructions file can be up to 64 KB. When a path is set but the file is
# missing, unreadable, or larger than that, generation stops and shows the reason
# instead of running without your instructions. The same holds for
# ai.pr.instructions below.
#
# The same ai.command also powers pull request descriptions. On the Branches or
# Commits panel, `ctrl+g` opens an "AI generate" menu with "Generate PR
# description". On a branch it asks for a base ref (prefilled with the default
# branch) and describes the branch against it; on a commit it describes that
# commit (or the current range). The result, a title and a markdown body, opens
# in a preview you can copy from (y body, t title, a both, or drag to select) and
# regenerate with r; it is kept for the session, so reopening the same source
# shows it again without another call. Customize the style with a PR instructions
# file; like the commit one it is opt-in (unset loads nothing) and located by
# this path (relative to this config file's directory, or absolute):
ai.pr.instructions =                # e.g. ./pr-instructions.md
# with the same optional `# Title` / `# Body` sections. Remap the key with
# `key.ai_generate`.
#
# Back-compat: the older flat keys still work as aliases (`ai_command`,
# `auto_generate_commit_title`, `auto_generate_commit_description`,
# `ai_commit_style_defaults`).

# Seconds between idle background working tree refreshes (git status, run
# off the interface thread). On a big repo a tight interval makes git status
# thrash; default 10. Set to 0 to disable the periodic refresh (it still
# refreshes after operations and when the terminal regains focus).
refresh_interval_secs = 10

# Seconds between quiet background `git fetch`es so the incoming commit
# count (the inbound arrow) updates on its own. Ahead and behind are
# measured against the remote tracking ref, which only advances on a fetch.
# It never prompts: if the remote needs credentials (and no helper has them
# cached) it fails silently. Set to 0 to disable. Default 60.
fetch_interval_secs = 60

# Seconds between cheap external change checks. A fingerprint of every ref is
# polled on this tighter cadence (via `git show-ref`, which does not scan the
# working tree, so it is far lighter than git status), and a full refresh runs
# only when it changes. This is what makes an external commit, checkout, branch
# update, or fetch result in another terminal show up in the Branches and
# Commits panels within a couple of seconds instead of waiting out
# refresh_interval_secs. Set to 0 to disable the poll (history still refreshes
# on the slower working tree cadence, after operations, and on focus). Default 2.
external_change_interval_secs = 2

# Look for a newer ziggity release once everything has loaded, and show a badge
# on the main panel when there is one. It is a single `git ls-remote` of
# ziggity's own release tags on GitHub, once per launch, in the background. It
# sends nothing about you or your repositories, stays quiet when it fails, and
# never installs anything. Set to false to turn it off; `u` in the Status panel
# still checks when you ask. Default true.
update_check = true

# Side panel layout: the Status panel is a fixed height, the Files, Branches
# and Commits lists share the rest equally, and Stash stays small unless it
# is focused. Enable the accordion to grow the focused list panel.
expand_focused_side_panel = false  # focused list panel expands, others shrink
# How much bigger the focused panel gets. It is a weight, so higher values make
# the focused panel dominate and the others shrink further (they never go below
# a readable minimum). Try 5 or more for a strong effect; 2 is a gentle nudge.
# The weight shapes the layout on a tall terminal. On a short one the panels no
# longer fit stacked at full size, so the focused panel takes the remaining space
# and the others collapse to a single title bar (regardless of this setting).
# Make the terminal taller to get the weighted layout back.
expanded_side_panel_weight = 2
# Collapse the Status panel to a single title bar, like the other side panels,
# so its rows go to the Files, Branches, and Commits lists. The collapsed bar
# still shows repo, branch, and ahead/behind. The panel springs back to full
# size on its own whenever it has something you should not miss: a running
# operation, a merge, rebase, or bisect in progress, an active diffing base, or
# while you have it focused. Default off.
collapse_status = false
staging_split = auto               # staging layout: off | on | auto (default)

# Open the file lists (the Files panel and a commit's or branch's changed
# files) in directory-tree mode instead of a flat list, so you don't have to
# press ` on every launch. Default off; ` still toggles it at runtime.
show_file_tree = false

# Pressing the number key of the panel that already has focus moves to its next
# tab, so `3` walks Local, Remotes and Tags. Default on; false makes a number
# key only focus its panel.
switch_tabs_with_panel_keys = true

# Show each local branch's pull/merge request status in the Branches panel as a
# state coloured #<number>, fetched in the background via the host CLI (gh for
# GitHub, glab for GitLab, which already hold your auth). On by default: it
# activates when the tool is installed and authenticated and the remote is
# GitHub or GitLab, and stays silent otherwise. Set false to disable it.
pr_status = true
# Local Branches panel ordering: date (default) | recency | alphabetical
branch_sort_order = date
# Files panel ordering. `name` (default) sorts by path, so a file keeps its
# place as its git status changes and staging a long list never scrambles the
# cursor. `status` groups by state instead: staged, then unstaged, then
# untracked, and by path within each group.
file_sort_order = name             # name (default) | status

# Inline commit graph in the Commits panel: a `git log --graph`-style DAG drawn
# one row per commit, in each author's colour, so merges and branch topology
# read at a glance without opening the ctrl+l overlay. `on` (default) always
# draws it, `focused` only while the Commits panel is the active panel (handy on
# a narrow side panel), `off` never.
commit_graph = on                  # on (default) | focused | off
# Initial scope of the ctrl+l commit-graph overlay: `current` (default) shows the
# current branch and its upstream; `all` shows every branch (where the hollow
# HEAD node stands out among the other refs). `a` toggles it live inside the
# overlay; this just sets which scope it opens with.
commit_graph_scope = current       # current (default) | all
# Whether `f` (fetch) prunes remote-tracking branches that were deleted on the
# remote. `git` (default) follows your own git `fetch.prune` config (set
# `git config fetch.prune true` to prune). `on` always prunes (`--prune`); `off`
# never prunes (`--no-prune`). Applies to the manual fetch, a per-remote fetch,
# and the periodic background fetch alike, so a deleted branch disappears from the
# Remotes tab and turns "(upstream gone)" on Local, matching what git considers gone.
fetch_prune_mode = git             # git (default: follow git's fetch.prune) | on | off
# How `p` (pull) behaves. `git` (default) runs `git pull`, which follows your own
# git `pull.rebase` config (set `git config pull.rebase true` for rebase pulls).
# `menu` opens a menu to pick merge, rebase, fast-forward-only, or "Reset to
# remote" (a hard reset of the branch onto its upstream that discards local
# commits and uncommitted changes, asked for first). The menu only appears when
# the branch has local commits, since a pull with none can only fast-forward and
# there is nothing to choose.
pull_mode = git                    # git (default: follow git's pull.rebase) | menu
# How the live `/` name filter (Files, branches, commits, remotes, tags)
# matches. `substring` (default) requires each whitespace-separated term to
# appear as a contiguous run, so typing `di` keeps `diff` but not `android`.
# `fuzzy` matches characters in order but not necessarily adjacent, so `di` also
# keeps `android`. Both are smart case: lowercase matches any case, an uppercase
# letter makes that term case-sensitive.
filter_mode = substring            # substring (default) | fuzzy
# HEAD log ordering. `date` (default) is git's native reverse-chronological
# order, newest commit first. `topo` keeps a branch's commits contiguous so the
# graph lanes stay clean, at the cost of a commit's row no longer following its
# timestamp; it relies on git's commit-graph cache (refreshed in the background
# on startup) to stay fast on huge repos. `author_date` orders by the author
# timestamp instead of the commit timestamp. This applies to the Commits panel,
# the inline graph, and the ctrl+l graph overlay alike, so every view agrees on
# chronology.
log_order = date                   # date (default) | topo | author_date

# Bottom hint bar wrapping. When the quick key hints do not fit the terminal
# width, ziggity can continue them on the next line (and the next) instead of
# truncating. This is the maximum number of rows the hint bar may use. `1`
# (default) keeps the classic single line, truncating hints that overflow (press
# `?` for the full list). Set `2` to allow one extra line, a larger number for
# more, or `full` to wrap onto as many rows as the hints need. `0` turns the bar
# off entirely and hands the row back to the panels; it still appears for prompts
# that need it (commit, filter, confirmations). When wrapping is on, the bar's
# height is stable across navigation: it is sized to the busiest panel, not the
# focused one, so moving between panels never shifts the layout. Its height
# changes only with the terminal width, or when a long status message pushes the
# hints to reflow onto another row. The bar never takes more than half the screen.
footer_hint_rows = 1               # 1 (default, single line) | any number | 0 (off) | full

# Editor for `e`. Resolved in order, first one set wins: editor_command,
# editor_preset, then git core.editor / $GIT_EDITOR / $VISUAL / $EDITOR, then
# vim. Full details under "Editor" below.
editor_preset =                    # vi | vim | nvim | lvim | nano | emacs | micro | helix | kakoune | vscode | sublime | zed | bbedit | xcode
editor_command =                   # explicit command, e.g. "code --reuse-window -- {{filename}}"; overrides editor_preset. Add {{line}} to open at the line under the cursor, e.g. "myed +{{line}} {{filename}}". A GUI editor also needs editor_in_terminal = false (a bare command otherwise suspends the TUI)
editor_in_terminal =               # empty = use the editor's own default | true = force suspend the TUI | false = force just launch

# Action feedback. Default: silent success plus a bottom bar summary, and
# dialogs only on failure.
result_dialog = on_error    # on_error (default) | always | never
command_output = show       # show (default) custom command output in a dialog,
                            # or `silent` to follow result_dialog instead

# Skip the confirm prompt for individual destructive actions (all default
# false, i.e. confirmations stay on). Names match the action:
skip_confirm.discard_all = false
skip_confirm.amend = false             # confirm before `A` amends the last commit
skip_confirm.drop_commit = false       # confirm before `d` drops a commit
skip_confirm.squash_commit = false     # confirm before `s` squashes a commit down
skip_confirm.merge_branch = false
skip_confirm.rebase_branch = false
skip_confirm.delete_tag = false
skip_confirm.delete_remote_branch = false
skip_confirm.remove_worktree = false
skip_confirm.remove_remote = false
skip_confirm.undo = false
skip_confirm.force_push = false        # auto --force-with-lease when a push is rejected
skip_confirm.force_push_plain = false  # auto --force when force-with-lease is rejected
skip_confirm.pull_reset_upstream = false  # confirm the pull menu's "Reset to remote"
skip_confirm.delete_fully_merged_branch = false  # confirm before `d` deletes a fully merged local branch (no commits are lost)
skip_confirm.delete_branch = false     # confirm before `d` deletes any local branch, fully merged or not; true also covers the line above
skip_confirm.force_remove_worktree = false  # confirm before removing a worktree that has modified or untracked files

# A few destructive actions have always run without asking. Their prompt is
# opt-in: these default to true (no prompt), so set one to false to be asked.
skip_confirm.discard_selection = true  # `d` on lines or a hunk in the staging view or the side-by-side review
skip_confirm.drop_stash = true         # `d` on the Stash panel (apply, pop, and creating a stash never ask)
skip_confirm.reset_hard = true         # hard reset from the reset menu, asked only when tracked changes would be lost

# Any keymap field can be remapped with key.<name>:
key.quit = q
key.refresh = R
key.file_filter = /
key.open_status_filter = ctrl+b
key.discard = d
key.commit = c
key.push = P
key.select = space
key.rename = R
key.fast_forward = f
key.reset = g
key.revert = t
key.range_select = v
key.paste_commits = V
key.select_branch_commits = *
key.toggle_tree = `
key.toggle_fullscreen = z
key.screen_mode_next = +
key.screen_mode_prev = _
key.conflict_menu = m
key.command_log = @
key.check_for_update = u         # in the Status panel

# Theme colors are terminal palette indices (0-255):
color.selected_bg = 4
color.inactive_selected_bg = 8   # selected row in an unfocused panel (dimmer)
color.active = 10
color.added = 10
color.removed = 9
color.staged = 10
color.unstaged = 9
color.warning = 11
color.hunk = 14
color.header = 13
color.accent = 14
color.muted = 8
color.hash = 3                   # commit short hashes in the log
color.tag = 3                    # a tag's annotation and subject in the Tags list
```

The AI helpers referenced by `ai_command` above:
[pi](https://github.com/earendil-works/pi) (the recommended one, covers
everything), [llm](https://github.com/simonw/llm) (any provider via an API key),
and [ollama](https://github.com/ollama/ollama) (local models).

Key values may be a single character or one of `space`, `enter`, `tab`,
`esc`, `backspace`, `ctrl+x`, or `alt+x`. Every binding is remappable via
`key.<name>`, every color via `color.<name>`.

## Custom commands

**Custom commands** bind a key to a shell command run in the repo root
(output in a dialog by default, or the message line with
`command_output = silent`; the view refreshes afterward):

```ini
command.E = git commit --amend --no-edit
command.ctrl+t = ctags -R .
```

Custom commands take precedence over built in bindings and only run when you
press their key. Because they can take over any key, including the ones you
navigate with, they are only ever read from your own files: `ZIGGITY_CONFIG`
and the repo's `.git/ziggity.ini`, never from the working tree (see
[Per repo config](#per-repo-config)).

## Staging Layout (`staging_split`)

The staging view (`enter` or `tab` on a file) shows one pane (the active
side) or two side by side (Unstaged | Staged). `staging_split` decides how
each file opens:

| `staging_split` | File with one side | File with staged **and** unstaged |
|---|---|---|
| `off` | single | single |
| `on` | split | split |
| **`auto`** *(default)* | single | **split** |

`\` toggles split or single for the **current file only**. It is not
remembered, so the next file always opens with the layout above. The layout
is chosen when a file opens and not redecided mid edit.

## Side-by-side review (`|`)

The Diff panel is unified (one column with `-` and `+` lines). To read a change
side by side, press `|` to open a full-screen review: the old file on the left
and the new on the right, lines aligned, file line numbers down each side, and
the changed words emphasized. Inside it, `j`/`k` (or `PageUp`/`PageDown`,
`Home`/`End`) scroll, `J`/`K` jump to the next and previous change, bringing its
header to the top, and `space` recentres on the selected hunk after you scroll away.
The current change is framed in a rounded panel titled with its hunk header, so
you can see at a glance which hunk `d` acts on; that header stays pinned to the
top while you scroll through the hunk. Clicking a line or the frame selects its
hunk (a common line between hunks selects nothing), `d` discards the
whole current hunk, `=` fills in the rest of a single file around its changes
(every unchanged line is shown, and each change stays its own boxed hunk that
`J`/`K` steps between), `^w` soft-wraps both columns kept line for line, `H`/`L`
pan, and `esc` returns. Both act on a single file, so `=` is offered for a
working-tree file, the staging view, or one file drilled into a commit, while `d`
(which changes the working tree) is offered only for the not-yet-committed cases;
a whole multi-file commit or a `W` comparison has no single "whole file" and is
read-only. Dragging the mouse over one column selects its text (the old file on
the left, the new on the right, never both) and copies it to the clipboard when
you release, leaving out the line-number gutters and hunk headers; `esc` clears
the selection before it leaves the review. A terminal too narrow for two columns
falls back to the unified view. From the staging view, `|` reviews the active
side and opens on the hunk the staging cursor is on, and `d` discards from that side.

## Editor (`e`)

`e` opens the selected file (in the Files panel, or a commit's file) in an
editor. Two things matter: which command to run, and whether ziggity should
suspend for it. A terminal editor like vim takes over the screen, so ziggity
suspends and resumes when you quit it; a GUI editor like VS Code is just launched
in the background. The three settings below decide both. They are tried in this
order, and the first one that is set wins:

1. **`editor_command`**: an explicit command you write. Put `{{filename}}` where
   the path should go (it is shell quoted for you; if you leave it out, the path
   is appended). ziggity cannot tell whether your command is a terminal or a GUI
   editor, so with `editor_in_terminal` left empty it assumes terminal and
   suspends for it. If your command is a GUI editor, add
   `editor_in_terminal = false`.

2. **`editor_preset`**: a named editor ziggity already knows, which fills in both
   the command and the suspend/launch behavior for you:
   - Terminal (ziggity suspends): `vi`, `vim`, `nvim`, `lvim`, `nano`, `emacs`,
     `micro`, `helix`, `kakoune`
   - GUI (ziggity just launches): `vscode`, `sublime`, `zed`, `bbedit`, `xcode`

   Common binary names work as aliases too: `code` and `code-insiders` mean
   `vscode`, `subl` means `sublime`, `hx` means `helix`, `kak` means `kakoune`,
   `xed` means `xcode`. An unknown name here is ignored and ziggity moves to the
   next step.

3. **Auto detection**: git `core.editor`, then `$GIT_EDITOR`, `$VISUAL`,
   `$EDITOR`. If the value is one of the presets or aliases above, that preset is
   used; otherwise the command runs as a terminal editor.

4. **Fallback**: `vim`.

`editor_in_terminal` is an optional override for that suspend or launch choice:
`true` forces suspend and resume, `false` forces just launch. Left empty it does
not override anything, so the behavior is whatever the chosen editor implies (a
preset's own default, or suspend for a bare `editor_command`). It is never a
third mode; at runtime the editor always either suspends or launches.

That means `editor_preset = vscode` is simply shorthand for
`editor_command = code --reuse-window -- {{filename}}` plus
`editor_in_terminal = false`. The preset just fills in the command and the "do
not suspend" behavior so you do not have to.

### Opening at a line

When you press `e` while navigating a diff, the editor opens at that line: the
cursor line in the staging or patch view, or the line at the top of a focused
Diff panel (the first change, when the panel is scrolled to the top). From a
file list the file just opens.

Every preset knows its editor's jump syntax (`nvim +42 -- file`,
`code --goto -- file:42`, and so on). For an `editor_command`, put `{{line}}`
where the line number should go, e.g. `myeditor +{{line}} {{filename}}`; it is
filled with `1` when there is no line to jump to, and a command without it
simply opens the file. An auto-detected editor that is not one of the presets
also just opens the file.
