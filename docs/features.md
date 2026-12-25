# Features

The full feature reference. The [README](../README.md) carries the summary.
See also [keybindings.md](keybindings.md) for every key and
[configuration.md](configuration.md) for the settings each feature reads.

## Screenshots

A visual tour of the main features. Aside from the live mouse recording in
[comparison.md](comparison.md#the-mouse-works-everywhere), every image is
generated from a scripted session (the tapes live in [`assets`](assets))
against real repositories, in the TokyoNight Moon palette, at one shared
resolution.

### Staging by Hunk and Line

`enter` a file to open the staging view. Stage or unstage single lines or
whole hunks (`space`), with an optional split showing both sides at once.
Press `d` to discard instead of stage: it uses the same selection as `space`,
so `d` on a line throws that line away and `d` on a `@@` header throws away the
whole hunk. On the staged side `d` drops the change from the index as well, so
it is gone for good.

![Line level staging view](screenshots/02-staging.png)

### Commits & History

The Commits panel previews each commit's diff, including its GPG signature
status; `enter` opens the commit's changed files.

![Commits panel with diff preview](screenshots/03-commits.png)

The Commits panel draws an **inline commit graph** to the left of each commit
(a `git log --graph`-style DAG, one row per commit, in each author's color), so
merges and branch topology read at a glance. The checked-out commit (HEAD) is
drawn as a hollow node (`○`) so you can see where you are at a glance. It's on
by default; set
`commit_graph = focused` to show it only while the Commits panel is active, or
`off` to hide it. Commits are listed in `date` order by default (git's native
reverse-chronological order, newest first). Set `log_order = topo` to keep each
branch's commits contiguous for cleaner graph lanes (ziggity refreshes git's
commit-graph cache in the background on startup so this stays fast on huge
repos), or `log_order = author_date` to order by author timestamp.

`ctrl+l` opens the full-screen `git log --graph` DAG in git's own colors. By
default it shows the current branch **and its upstream**, so the commits you are
behind by are visible right away; `a` toggles all branches, and
`commit_graph_scope = all` makes it open in the all-branches view. The
checked-out commit (HEAD) is drawn as a hollow node (`○`), which stands out most
in the all-branches view where HEAD sits among the other refs. Branch and tag
names are drawn as filled labels rather than plain colored text, so they read
clearly even on the highlighted cursor row. Jump to HEAD with
`@`, or to a commit's first parent with `p`. `space` resets the current branch
to the commit under the cursor (soft / mixed / hard), handy for rewinding to
the last merge; the hint only appears for a commit on the current branch, since
that is the only valid `git reset` target.

![Commit graph viewer](screenshots/04-commit-graph.png)

Full interactive rebase: press `i` on a commit to open a plan editor, mark
`pick` / `drop` / `squash` / `fixup` / `edit`, reorder with `ctrl+j` and
`ctrl+k`, then run it.

![Interactive rebase plan editor](screenshots/10-rebase-plan.png)

### Editing Commit Metadata

Press `a` on a commit to edit its metadata: the author name and email, the
committer name and email, the author date, the committer date, or both dates at
once. Setting or resetting the committer keeps its date (and the whole author)
exactly as it was. Each date option offers
"Set to now" or a prompt prefilled with the commit's current value, and the
input is validated before anything is rewritten, so a typo is rejected up front
instead of stranding a half finished rebase. Editing one date leaves the other
exactly as it was; the "author & committer date" option applies the same value
to both. The preview shows the author and committer dates side by side (via
`git show --pretty=fuller`) so you can confirm the change took effect.

![Edit commit metadata menu, with the author and committer dates in the preview](screenshots/23-commit-metadata.png)

### Committing

`c` opens the commit dialog: a summary line plus an optional multiline body,
a live character count nudging the 50/72 rule, and optionally a
`prepare-commit-msg` hook prefill. In the body, the up and down arrows move
between lines and the mouse wheel scrolls it, so a long description stays easy
to navigate even past the visible area. The summary and description behave like
a small text editor: click to place the caret (and focus that field), drag to
select, `shift` with the arrows / `home` / `end` to select from the keyboard,
`ctrl+c` to copy, and typing or `backspace` replaces the selection. A mouse drag
also copies on release.

![Commit message dialog](screenshots/08-commit-dialog.png)

**AI-assisted authoring (optional).** Set `ai.command` to a CLI that reads a
prompt on stdin and prints a completion (for example
[`pi -p`](https://github.com/earendil-works/pi),
[`llm`](https://github.com/simonw/llm), or
[`ollama run <model>`](https://github.com/ollama/ollama)) and the commit dialog
gains AI generation. ziggity treats
the command as a black box, so the provider, model, and key or subscription all
live in that tool; nothing AI-related appears until it is configured. Then:

- `ctrl+g` generates (or regenerates) the focused field: the title when the
  summary is focused, the body when the description is. For a new commit it reads
  the staged diff; when you reword, amend, or edit a cherry-picked message it
  reads that commit's own diff instead, so the message describes the right
  changes. The title targets `commit_summary_limit` characters and the body is
  reflowed to `commit_body_guide` columns (50 and 72 by default), so the AI
  follows the same length conventions the dialog already nudges you toward.
- `ai.commit.auto_title` / `ai.commit.auto_description` start generation
  automatically when the dialog opens (concurrently, never blocking it). A
  spinner shows in each field while it works.
- You can type at any time; a generated result never overwrites text you have
  edited, and a failure is a small in-field note (`ctrl+g` to retry), never a
  blocker. Generated text is ordinary editable text once inserted.
- The style is steerable. By default ziggity adds its own guidance (imperative
  subject, no trailing period, follow your recent commits; a body that explains
  the motivation), which you can turn off with `ai.commit.style_defaults = false`.
  For project or personal conventions (Conventional Commits, tone, ticket refs),
  point `ai.commit.instructions` at a Markdown file; it is opt-in (unset loads
  nothing) and located by that path, relative to the config file's directory or
  absolute. It is fed into the prompt and can use `# Title` / `# Body` sections.
  A file that is set but cannot be used (missing, unreadable, or over 64 KB)
  stops the generation with the reason, rather than being skipped.
  See [configuration.md](configuration.md) for details and an example.
- The same `ai.command` also drafts pull request descriptions. On the Branches or
  Commits panel, `ctrl+g` opens an AI-generate menu with "Generate PR
  description": on a branch it asks for a base ref (prefilled with the default
  branch) and describes the branch against it; on a commit it describes that
  commit or the selected range. The generated title and markdown body open in a
  preview you copy from (`y` body, `t` title, `a` both, or drag to select), with
  `r` to regenerate and `b` to re-pick the base (branch). It is kept for the
  session, so reopening the same branch or
  commit shows it without a new call; if the branch has moved on since, the
  preview flags it as outdated so you can regenerate. Style is customizable by
  pointing `ai.pr.instructions` at a Markdown file, located like
  `ai.commit.instructions`.

### Branches & Tags

The Branches panel shows ahead and behind arrows, upstream tracking and per
ref actions (merge, rebase, reset, checkout, and more); the Tags tab lists
tags with their messages.

![Branches panel](screenshots/05-branches.png)

![Tags tab](screenshots/06-tags.png)

### Stash

A Stash panel with a diff preview. The stash menu (`s`) offers every variant
(all, plus untracked, staged only, unstaged only, a single file, keep the
working tree), each with an optional message, and `w` writes any stash to a
`git apply` ready patch file.

![Stash panel](screenshots/07-stash.png)

![Stash menu](screenshots/12-stash-menu.png)

### Diffing & Menus

Mark any ref and diff another against it (`W`), with reverse and merge base
options. Destructive actions route through clear, explicit menus.

![Diffing menu](screenshots/14-diffing-menu.png)

![Reset menu](screenshots/13-reset-menu.png)

### Recent Repositories

`ctrl+r` opens the recent repositories switcher: every repo you have opened
before, aligned as name, branch, and path. `j` and `k` or the wheel move the
highlight, `H` and `L` pan long paths, `enter` switches in place, and `d`
removes an entry.

![Recent repositories switcher](screenshots/19-recent-repos.png)

### Help & the About Screen

`?` opens the keybindings overlay, scrolled to the panel you are on. Inside it,
`/` searches: type at least two characters to highlight every match in place
(the current one stands out and briefly pops), `enter` or `n` jump to the next
match and `N` to the previous, and esc clears the search. Selecting the Status
panel shows an about screen with a live animation, the repository link, and a
clickable support link.

When a newer ziggity has been released, a badge on the top border of the main
panel says so, without getting in the way of anything. The about screen adds the
new version with a link to the release notes. ziggity looks once per launch,
after everything has loaded, and never installs anything itself.
`update_check = false` turns it off. Press `u` in the Status panel to check at
any time and get an answer either way.

![Keybindings help overlay](screenshots/09-help.png)

![About screen](screenshots/11-about-splash.png)

The animation itself is in the [README](../README.md).

## Full feature list

### Working tree & staging

- Files panel from `git status --porcelain -z`; stage or unstage a file
  (`space`) or everything (`a`).
- Staging by hunk and line: `enter` opens a staging view to stage or unstage
  single lines (`v` for a range) or whole hunks (`tab` switches the unstaged
  and staged sides; `\` toggles the split view, see
  [Staging layout](configuration.md#staging-layout-staging_split)). `d`
  discards the selected line(s) or hunk instead of staging them, at once by
  default; set `skip_confirm.discard_selection = false` to be asked first.
  Untracked files open too, every line shown as an addition: staging some of
  them adds the file with just those lines, and git's line ending rules and
  filters apply as they would for `git add`. Discarding the whole hunk of an
  untracked file is refused there (it would delete the file); use the Files
  panel's discard menu.
- Directory tree view (`` ` ``) for working tree files **and** a commit's or
  branch's file list: a `/` root, collapsible folders (`enter`), single child
  chains compressed to `a/b/c`. Selecting a folder shows the combined diff
  beneath it; in the Files panel `space` stages the whole folder. Set
  `show_file_tree = true` to start in tree mode on every launch.
- Live path filtering (smart case substring, each whitespace-separated term;
  set `filter_mode = fuzzy` for scattered-subsequence matching) with recent
  filter recall, plus a status filter (staged, unstaged, tracked, untracked).
- Discard a file, or a whole folder in tree view (`d` on a directory), via a
  menu (all, or unstaged only), or discard everything (`D`, confirmed). Ignore
  or exclude a file (`i`): a menu adds it to the shared, committed `.gitignore`
  or the local, uncommitted `.git/info/exclude`. Copy a path (`y`).
- Picks up history that moved outside ziggity (a commit, checkout, branch
  update, or fetch in another terminal) within a couple of seconds, via a cheap
  refs poll you can tune with `external_change_interval_secs`. A scoped periodic
  refresh and a full refresh when the terminal regains focus keep the working
  tree current too.

### Branches, tags & remotes

- Branches panel from `git branch --format`: a "time ago" column, per branch
  tracking status (`✓` in sync, `↑` and `↓` for ahead and behind, `(gone)`),
  and the upstream ref shown only when it is not the obvious
  `origin/<same name>`.
- Branch actions (Local tab): new (`n`), rename (`R`), delete (`d`), merge
  (`M`), rebase (`r`), fast forward (`f`), checkout by name (`c`), reset
  (`g`), force checkout (`F`), tag (`T`), move commits to a new branch (`N`),
  open the pull request (`G`, the branch's own PR/MR if it has one, else the
  create page), sort menu (`s`), copy the branch / tag / remote name (`y`).
- Deleting a local branch (`d`) is one action that works out what the branch
  needs, and it always asks first. If all its commits are also on the current
  branch, on its upstream, or on `main` / `master`, no work is lost and the
  question is a plain "Delete branch x?". Otherwise the question says the
  branch is not fully merged, under a "Force delete branch" title, so the two
  are easy to tell apart. Set `skip_confirm.delete_fully_merged_branch = true`
  to turn off just the first question and keep the one that protects unmerged
  commits, or `skip_confirm.delete_branch = true` to turn off both. A range
  selection asks once for the whole range. The status line and the command
  log (`@`) keep the commit each deleted branch pointed at, so you can create
  it again.
- A branch checked out in another worktree is marked `(worktree)` in the
  list. Git will not delete it while that worktree holds it, so `d` offers to
  remove the worktree, or to detach it (the worktree and its files stay, on a
  detached HEAD), and then asks and deletes the branch. A worktree with
  modified or untracked files is removed only after one more confirmation. The
  same question appears when you remove such a worktree from the Worktrees
  tab.
- Pull/merge request status per branch: after the sync status, each local
  branch shows its PR/MR as a state coloured `#<number> - <State>` (green Open,
  yellow Draft, purple Merged, red Closed). Fork PRs are ignored so they never
  false-match a same-named local branch. Fetched in the background via the host
  CLI (`gh` for GitHub, `glab` for GitLab), which already hold your auth, so no
  token is stored. On by
  default and silent when the tool is absent, the host is unsupported, or you
  are not logged in; disable with `pr_status = false`.
- Tags tab: checkout (`space`, detached), create (`n`, lightweight or
  annotated; overwrite prompts for `--force`), push to a remote (`P`), reset
  onto it (`g`), delete (`d`, local, remote, or both). One remote skips the
  remote prompt.
- Remotes tab: list remotes, drill into a remote's branches, add (`n`), edit
  URL (`e`), remove (`x`), set the current branch's upstream (`u`), delete a
  remote branch (`d`).
- Worktrees and Submodules tabs (Files panel): list, create or add, open,
  update, remove, a submodule bulk menu (`b`), and **switching repositories
  in place**. `space` or `enter` on a worktree reroots the app onto it as a
  flat switch between siblings (the Worktrees list still shows every worktree
  to switch back through). `enter` on a submodule drills into it instead, with
  a `parent / current` breadcrumb and `esc` to walk back out.

### Commits & history

- Recent commits from `git log`, loaded incrementally (the log grows as you
  scroll toward the end, so it is never capped), each row showing the
  author's initials in a stable per author color and a highlighted
  [Conventional Commits](https://www.conventionalcommits.org/) prefix (type
  in accent, scope muted, breaking `!` in red;
  `highlight_conventional_commits`). The short hash is tinted by push state:
  **red** for commits not yet on the remote, the usual yellow once pushed.
- Three tabs (`[` and `]` to switch): **Commits**, a **Reflog** recovery view
  (checkout `space`, reset HEAD `g`, branch `n`), and a **Divergence** view
  of the current branch versus its upstream, with `↑` outgoing commits
  grouped above `↓` incoming ones. The Divergence tab is read only: checkout,
  branch off, copy, paste and diff work; history editing keys are disabled.
- Commit (`c`), commit `--no-verify` (`w`), amend (`A`) in a centered editor
  with a summary line and optional multiline body (`tab` switches fields).
  The editor nudges you toward the
  [50/72 rule](https://dev.to/noelworden/improving-your-commit-message-with-the-50-72-rule-3g79):
  the summary shows a live character count (yellow, turning red once it
  exceeds `commit_summary_limit`, default 50), and the description shows a
  soft vertical guide at the body wrap column (`commit_body_guide`, default
  72, `0` off). When the editor opens, the repo's `prepare-commit-msg` hook
  runs (as it would for an interactive commit) and prefills the fields,
  editable before you commit (`prepare_commit_msg_hook = true`, disable to
  skip it). An unfinished message is not lost: if you cancel the editor **or
  the commit fails** (a rejecting `pre-commit` hook, a signing error, nothing
  staged), the draft is kept and restored the next time you press `c`, and it
  even survives quitting (persisted under `.git`). It is cleared only once a
  commit actually lands.
- Amend (`A`) folds the staged changes into the last commit and keeps its
  message (after a confirmation). Set `reword_on_amend = true` to instead open
  the message editor prefilled with that commit's message, so you can reword it
  while amending in one step. To reword a commit without amending, use `r` on
  the Commits tab.
- Per commit: reset (`g`, soft, mixed or hard), revert (`t`), checkout
  (`space`, detached), branch from it (`n`), move commits to a new branch
  (`N`), tag (`T`), and a copy menu (`y`: hash, subject, author).
- Edit commit metadata (`a`): change the author name and email, the committer
  name and email, the author date, the committer date, or both dates at once.
  Editing the committer identity preserves its date and the author. The date
  prompts prefill with
  the commit's current value (ISO 8601) and validate the input before rewriting,
  so a typo is rejected up front rather than stranding a rebase. Editing one date
  leaves the other exactly as it was; the combined option sets both to the same
  value.
- GPG signatures: a signed commit's diff shows git's verification block
  (`--show-signature`), and `x` verifies the selected commit's signature on
  demand (result in a dialog), with no per row cost.
- A navigable changed file list per commit (`enter`); `d` there discards a
  file's changes from that commit (rebase plus amend).
- Commit graph viewer (`ctrl+l`): the real `git log --graph` DAG in git's
  colors, loaded off the interface thread. The default view shows the current
  branch and its upstream (so incoming commits are visible); `a` toggles all
  branches. `@` jumps to HEAD, `p` to the first parent, `enter` jumps the
  selection; mouse scroll, drag and click supported.
- Log filtering (`/`): by message (`--grep`), author, or path; persists
  across refreshes and shows in the panel title.
- Bisect (`b`): mark the selected commit good or bad, then keep marking
  until the first bad commit is found.

### Interactive rebase & patches

- Per commit interactive rebase: drop (`d`), squash (`s`), fixup (`f`), edit
  (`e`), reword (`r`), move (`ctrl+j` and `ctrl+k`), mark a fixup/amend (`F`),
  autosquash (`S`). Drop and squash confirm first (rewriting history), skippable
  via `skip_confirm.drop_commit` / `skip_confirm.squash_commit`. Dropping a merge
  commit uses a dedicated `git rebase --onto <merge>^1 <merge>` path (removing the
  merge and the side it brought in) with its own confirmation. `f` opens a
  small menu (plain fixup, or keep this commit's message via `fixup -C`), and
  `S` opens one too: autosquash the fixups above the selected commit, or down to
  a branch you pick (folding every fixup your branch added since it forked from
  that branch, `base = git merge-base`). `F` marks your staged changes to fold
  into the selected commit later (with `S`): a plain `fixup!` (keeps the target's
  message) or an `amend!` (you write a new message in the commit dialog, and the
  staged changes fold in too).
- Rebase plan editor (`i`): compose a plan for the commits down to the
  selected one, mark each action (with range select to mark or reorder many
  at once), then run it as one rebase.
- Cherry picking: copy commits to a clipboard (`c`), clear (`C`), and paste with
  `V`, which opens a menu: plain cherry-pick onto HEAD (keeps each message),
  paste and edit the message (folds the copied commit(s) into one new commit
  whose message you write), or paste without committing (`--no-commit`, leaving
  the changes staged for you to commit). This also works while drilled into a
  branch's commits in the Branches panel (Local or Remotes tab), so you can copy
  a commit from another branch and paste it straight onto the current one. Once
  commits are copied, `V` also pastes from the Local branch list itself (the
  footer shows the hint): it cherry-picks onto the selected branch, checking out
  a non-current branch first (the menu says which branch it targets).
- Custom patch building (`ctrl+p`): toggle files into a patch (`space` in a
  commit's file list), then apply it to the working tree (forward or
  reverse), remove it from its source commit, or reset it.
- `rebase --onto` from a marked base (`B`), and mid rebase amend (`m` can
  amend the stopped `edit` commit and continue).
- Conflict resolution: `enter` on a conflicted file opens a per conflict
  resolver with line numbers. `j` and `k` walk between conflicts, `o` and `t`
  keep ours or theirs for the current one, `b` and `B` keep both sides with
  ours or theirs first (so you can combine them without an editor), `u` undoes
  the last pick, and the file is staged automatically once the last conflict is
  resolved. The selected conflict tints ours green and theirs red and labels
  each side on its marker, so you never have to remember that `<<<<<<< HEAD`
  is ours. `space` opens a menu with every route to a resolution: the same
  per conflict resolver, take ours or theirs for the whole file, open the file
  in your editor, or mark a file as resolved by staging it as it is now (even
  with markers still in it, if that is what you want). When you edit in your
  editor, ziggity re-reads the file on exit and stages it for you the moment
  the conflict markers are gone. `m` still offers the whole operation
  continue and abort actions; `MERGING` or `REBASING` shows in the Status panel.
  See [Resolving merge conflicts](conflict-resolution.md) for a full walkthrough
  with screenshots.

### Multi selection, diffing & stash

- **Range select** in any list: `v` toggles a sticky range, `shift+arrows`
  extend one, `*` (Commits) selects every commit unique to the branch. The
  action key then applies to the whole range: stage, discard or edit files,
  drop, squash, fixup, edit, move, revert or copy commits, delete branches or
  tags, drop stashes, toggle commit files into a patch, or discard files from
  a commit.
- Diffing mode (`W`): press `W` on a commit or branch to mark it as the base
  (the row keeps a colored diamond marker and an explanatory note opens),
  select another ref, and the main panel shows `git diff` between the two.
  `W` again opens the options: invert the direction, switch the dots, enter
  an arbitrary ref, or exit. The Diff title always shows the live state in
  git's own notation with the real ref names (`main...feature/login`, with a
  full SHA shortened to its short hash): `base..selected` is the full two
  dot difference, `base...selected` the three dot view (only the selected
  side's changes since the refs diverged, what a pull request shows), and
  inverting swaps the order around the dots. Branch bases default to three
  dots, commit and tag bases to two. While diffing mode is on, the Status
  panel keeps a diamond-marked banner naming the base and the dot mode, with
  a reminder that `esc` exits and `W` opens the options, so the mode is never
  hidden. Diffing is only a view: commit, push, pull and the other actions
  keep working normally on the current branch and leave the mode untouched.
- Stash menu (`s`): stash all, all plus untracked, staged only, unstaged only,
  just the selected file, or keep everything (snapshot into a stash, untracked
  files included, while leaving the working tree untouched). Each asks for an
  optional message (empty = git's default `WIP on ...` name). Apply, pop,
  drop, rename (`r`), or write to a patch file (`w`, producing
  `stash-<n>.patch`, untracked included, `git apply` ready) on the Stash
  panel.

### UX & quality of life

- **Calm feedback:** fast actions succeed silently with a one line summary;
  only failures pop a dialog. Slow multistep actions (merge, rebase,
  autosquash, patch apply, fast forward, bisect) and network operations
  (fetch, pull, push) run off the interface thread with a spinner while
  navigation stays live. Tunable via `result_dialog` and `command_output`.
- **Fetch, pull and push that never block** (`f`, `p`, `P`) with a status
  indicator.
- **Credential entry in the app:** on an HTTPS auth failure, a username plus
  masked token prompt feeds git for the session. No external helper needed,
  and a stale keychain entry cannot shadow what you type.
- Safe undo of the last operation (`ctrl+z`, reflog reset after
  confirmation); undoing a commit or amend keeps the changes staged instead
  of losing them.
- Recent repositories switcher (`ctrl+r`): jump to another repo you have
  opened before, without restarting (see
  [comparison.md](comparison.md#jump-between-repositories)).
- Find the fixup base for a staged change and make a `fixup!` (`ctrl+f`, via
  blame).
- Side-by-side review: `|` opens a full-screen view of the current diff with the
  old file on the left and the new on the right, lines aligned, file line numbers
  down each side, and the changed words emphasized. `j`/`k` scroll, `J`/`K` jump
  between changes, bringing each one's header to the top (the current change is
  framed in a rounded panel titled with its hunk header), `d` discards the whole
  current hunk, `=` fills in the rest of a single file around its changes (each
  change stays its own boxed hunk), `^w` soft-wraps both columns kept line for
  line, and `esc` returns. A terminal too narrow for two columns falls back to
  unified.

  ![Side-by-side review, the selected change boxed with its header pinned](screenshots/27-side-by-side-review.png)

  ![The same review with `=`, the whole file filled in around the boxed hunks](screenshots/28-side-by-side-whole.png)

- Mouse text selection with automatic copy in the diff panel, one column of the
  side-by-side review (drag over the old or new file, line numbers and hunk
  headers left out), the read only dialogs, and the footer message line (drag the
  lower left log to copy it) (OSC 52); copy the selected item (`y`: a file path,
  commit, branch, tag,
  stash ref or the whole diff, by panel); open a commit or branch on
  its remote host (`o`), with the right URL shape for GitHub, GitLab and
  Codeberg.
- Terminal integration: bracketed paste, so a pasted multiline commit message
  never submits early; focus events, which pause animations and background
  refreshes when the window loses focus; and the kitty keyboard protocol
  where available. Colors stay within the standard ANSI palette and a curated
  256 color set, so the interface is readable on a stock terminal as well as
  a truecolor one (see
  [comparison.md](comparison.md#at-home-in-any-terminal)).
- Panel sizing: `z` maximizes the Diff panel to full screen (`z` or `esc` to
  exit); `+` and `_` cycle the focused side panel through normal, half and full,
  with a `[half]`/`[full]` badge in the footer while it is enlarged. The
  `expand_focused_side_panel` option grows the focused list panel by default,
  and `collapse_status` shrinks the Status panel to a single title bar (it
  expands back on its own during an operation, a merge, rebase, or bisect, a
  diffing base, or while focused).
- Command log overlay (`@`), themeable colors, fully remappable keys, and
  user defined custom commands.
