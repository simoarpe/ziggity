# Changelog

All notable changes to ziggity are recorded here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and ziggity aims to
follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

How it works: add a bullet under `## [Unreleased]` as you land a user-facing
change, grouped under `Added`, `Changed`, `Fixed`, `Removed`, `Deprecated`, or
`Security`. When `release.sh` cuts a release it stamps the Unreleased section
with the version and date, so whatever you wrote there becomes the published
GitHub release notes (and the release Atom feed entry). Keep entries short and
written for someone using ziggity, not reading the diff.

Releases before 0.55.0 are listed on the
[GitHub releases page](https://github.com/simoarpe/ziggity/releases).

## [Unreleased]

## [0.77.0] - 2026-12-25

### Added
- ziggity now tells you when a newer version is out: a small badge appears on
  the top border of the main panel, where it covers nothing and interrupts
  nothing. The about screen (press `1`) shows the new version too, with a link
  to the release notes. ziggity looks once per launch, after everything has
  loaded, by asking GitHub for its own release tags with `git ls-remote`. It
  sends nothing about you or your repositories, stays quiet when you are
  offline, and never installs anything itself. Set `update_check = false` to
  turn it off.
- `u` in the Status panel checks for a newer version right away and tells you
  the result, also when there is nothing new or GitHub cannot be reached. It
  works with `update_check = false` too. Remap it with `key.check_for_update`.

### Fixed
- `ziggity --version`, `--help` and error messages no longer overwrite the
  start of a file when their output is redirected into one that already has
  text in it, for example with `>>`.

## [0.76.0] - 2026-12-14

### Fixed
- On Windows, opening a file in a terminal editor such as Neovim (`e`) no
  longer leaves the editor ignoring every key. ziggity kept a Windows key
  reporting mode switched on while the editor ran, so the editor received
  input it could not read and the only way out was to kill the terminal. The
  mode is now switched off before the editor starts and back on when it exits.
  This has been broken since 0.61.0. The same fix covers the editor opened to
  resolve a conflict.

## [0.75.0] - 2026-12-09

### Fixed
- The Nix package builds again. Two tests added in 0.74.0 set up their
  repository with `sed`, which the Nix build does not provide while it runs the
  test suite, so both failed there and the build stopped. That affected
  `nix run github:simoarpe/ziggity` and any package built from the 0.74.0 tag.
  The tests now use only the shell itself. The released binaries, Homebrew and
  Scoop were not affected.

## [0.74.0] - 2026-12-09

### Fixed
- Staging or discarding a hunk or a line no longer waits for a full
  `git status` every time. On a large repository that status takes around half
  a second, most of it spent looking for untracked files, and the staging view
  ran it before it would take the next key. Pressing `space` or `d` several
  times in a row fell seconds behind. ziggity now asks git about the one file
  you changed, which takes a fraction of that, and runs the full status in the
  background. On a repository of 64,000 files, staging 20 hunks in a row went
  from 12 seconds to under 2.
- Discarding one file after another (`d`, `enter`, `d`, `enter`) now discards
  each of them. The list kept showing the discarded file until the background
  status came back, so a quick second discard landed on the same file again
  and did nothing. On a large repository only the first of several took
  effect. A range or folder discard updates the list at once too.
- When a stash, a commit, a checkout or another background operation finishes,
  the files already in the Files panel now show their new state right away.
  The panel used to keep the old list until a full `git status` came back,
  around half a second later on a large repository, while the status line
  already reported the operation done. Popping or applying a stash puts its
  files on the list the same way.
- Discarding a hunk in the side-by-side review now updates the file's row in
  the Files panel right away when the review was opened from the staging view.
  Before, the row stayed as it was until the next refresh. Opened from the
  Files panel, the review no longer reloads branches, commits, and tags after
  a discard, which only changes one file.

## [0.73.0] - 2026-12-02

### Fixed
- Moving through a list no longer does word highlighting work for every line
  of the preview that opens in the main panel. Each time the selection moved,
  ziggity copied every line of the new preview to look for changed words, even
  in a branch log, which has none. Now only removed and added lines are
  examined. On a large repository, scrolling the branch list takes less than
  half the CPU it did, and a debug build, which pays heavily for each of those
  copies, no longer falls seconds behind the keyboard there.

## [0.72.0] - 2026-12-01

### Changed
- Deleting a local branch (`d` on the Local tab) is now a single action that
  always asks first. The menu that made you choose between "Delete branch" and
  "Force delete branch" is gone, and ziggity checks the branch itself:
  - If all its commits are also on the current branch, on its upstream, or on
    `main` / `master`, no work is lost and it asks "Delete branch x?".
  - Otherwise it asks "x is not fully merged. Delete it anyway?", under a
    "Force delete branch" title.
  - A range selection asks once for the whole range.

  Two settings turn the questions off.
  `skip_confirm.delete_fully_merged_branch = true` skips only the first, so
  the one that protects unmerged commits stays.
  `skip_confirm.delete_branch = true` skips both.

  Before, the plain delete failed with git's error on every branch git calls
  unmerged, which includes every squash merged branch and every merged pull
  request whose remote branch was deleted. The force delete removed any branch
  with no question at all.
- A local branch that another worktree has checked out can now be deleted
  from the Branches panel. `d` offers to remove that worktree, or to detach it
  and keep its files, and then asks and deletes the branch. Before, both
  delete items failed with git's error. These branches are now marked
  `(worktree)` in the list.
- Removing a worktree that has modified or untracked files, or submodules, now
  asks whether to remove it anyway instead of failing with git's error. This
  applies on the Worktrees tab too. Set
  `skip_confirm.force_remove_worktree = true` to skip the question.

### Fixed
- A deleted branch can be found again: the status line and the command log
  (`@`) now show the commit it pointed at ("Deleted branch x (was abc1234)").
  The command log also shows the command that really ran. A forced delete used
  to be listed as `git branch -d`, without the branch name.
- `wrap_diff = true` in the config file now takes effect, so the diff panels
  can start with long lines wrapped. The setting was documented but never read,
  which left `ctrl+w` on every launch as the only way to turn wrapping on. Two
  more documented settings had the same problem and now work too:
  `highlight_word_diff = false` and `switch_tabs_with_panel_keys = false`. All
  three are now listed in `docs/configuration.md`. When you switch to a
  repository whose config sets a different `wrap_diff`, the diff panels follow
  it; otherwise a `ctrl+w` choice carries over.

## [0.71.0] - 2026-12-01

### Changed
- The per repo config file moved from `<repo>/.ziggity.ini` to
  `<repo>/.git/ziggity.ini`. If you have one, move it:
  `mv .ziggity.ini .git/ziggity.ini`. The old file is no longer read, and
  ziggity reminds you once at startup while it is still there. A relative
  `ai.commit.instructions` or `ai.pr.instructions` path in the file now
  resolves next to its new location, so `./x.md` becomes `.git/x.md`. All
  worktrees of a repository share the one file.
- An AI instructions file (`ai.commit.instructions`, `ai.pr.instructions`) can
  now be up to 64 KB, up from 16 KB.

### Fixed
- Selecting text with the mouse in a scrolling dialog no longer loses the
  selection when you scroll. Hold the button and turn the wheel: the selection
  stays on its text and grows with the view, so you can select more than one
  screen, and releasing copies all of it, including the lines that scrolled
  out of sight. This applies to the PR description preview, the operation
  result, the command log, and the keybindings help. Before, the wheel reset
  the selection, and a copy could never be longer than what was on screen.
- In the PR description preview, a selection that included the "From ..." line
  (or the failure message) could copy garbled text for that line.
- Text copied from a dialog with the mouse no longer picks up a line break
  wherever the dialog wrapped a long line to fit its width. The copy now reads
  as the original text does: a wrapped line comes out as one line, with its
  spaces, and real line breaks and blank lines stay as they are. This applies
  to the PR description preview (title and body), the operation result, the
  command log, the keybindings help, and the confirmation prompts.
- Switching to another repository inside ziggity (the recent repositories list,
  entering or leaving a submodule) now loads that repository's config. Before,
  the settings of the repository ziggity was started in stayed in effect, its
  custom commands included.
- An instructions file that is set but cannot be used no longer goes unnoticed.
  Before, a file that was missing, unreadable, or over the size limit was
  skipped without a word and the text was generated without your instructions.
  Now the generation stops before the AI command runs and tells you why, for
  example "pr-instructions.md is over 64 KB (70.4 KB)".
- A failed PR description generation now shows the reason in the preview (the
  first line of the AI command's error output), as commit message generation
  already did.
- Line staging and custom patches now work for files that use a textconv diff
  driver (a `diff=<driver>` attribute with `diff.<driver>.textconv` set, as for
  a document converter or a pretty-printer). The staging view and the patch
  builder showed the driver's converted text, so staging a line or applying the
  patch failed with "patch does not apply". They now show the file's own lines.
  A binary file with such a driver shows as binary there, since it cannot be
  staged line by line. The Diff panel and the review's whole-file view still
  show the converted text for reading.
- Discarding a hunk in the side-by-side review of a file shown through a
  textconv driver could write the driver's converted text into the file
  instead of the original lines. The review opened from the Diff panel shows
  the converted text, so `d` there is now refused for such files with a note
  to discard from the staging view (which shows the real lines) or the Files
  panel.

### Security
- A repository can no longer configure the ziggity of whoever opens it. The per
  repo config was read from the working tree, so a `.ziggity.ini` that came
  with a clone or a checked out branch could bind any key, including the ones
  you navigate with, to a shell command (`command.<key>`), or replace
  `ai.command` and `editor_command`. It is now read from the git directory
  only, which nothing git transfers can write to.

## [0.70.0] - 2026-11-29

### Added
- Untracked files can be staged line by line. `enter` on a new file opens the
  staging view with every line shown as an addition; staging some of them adds
  the file to the index with just those lines (the rest stay unstaged), and
  from then on it stages like any other file. git's line ending rules and
  filters apply exactly as they would for `git add`. Staging every line, or the
  `@@` header, simply adds the whole file. Discarding the whole hunk of an
  untracked file is refused in the staging view and the side-by-side review,
  since it would delete a file git has no copy of; the Files panel's discard
  menu still does that.

### Fixed
- Unstaging some lines of a newly added file no longer fails with "new file
  depends on old contents". Unstaging every line of it now makes the file
  untracked again (and the staging view stays open on it) instead of leaving
  an empty file in the index.
- Line staging, discarding, and the side-by-side review's discard now work for
  people who set `diff.noprefix`, `diff.mnemonicPrefix`, or a custom
  `diff.srcPrefix` in their git config. ziggity now always reads diffs with the
  standard `a/` and `b/` prefixes; before, `git apply` stripped part of the
  real path and failed with "does not exist in index".

## [0.69.0] - 2026-11-29

### Added
- Optional confirmations for three destructive actions that have always run
  without asking. They stay off by default, so nothing changes unless you turn
  them on: `skip_confirm.discard_selection = false` asks before `d` discards
  lines or a hunk in the staging view or the side-by-side review (the prompt
  opens over the review, so the hunk stays in view);
  `skip_confirm.drop_stash = false` asks before `d` drops stash entries
  (applying, popping, and creating a stash never ask); and
  `skip_confirm.reset_hard = false` asks before a hard reset from the reset
  menu, but only when there are tracked changes it would throw away.

### Fixed
- File names containing `*`, `?`, or `[` are now treated literally. git read
  them as patterns, so staging a file named `file[1]` also staged `file1`, and
  discarding it also threw away the changes in `file1` (or deleted `file1` if it
  was untracked). Staging, unstaging, discarding, resolving a conflict, and the
  per-file diffs now all name exactly the selected file.
- Dropping or renaming a stash no longer hits the wrong entry when the stash
  list changed after you selected it (for example, a stash made or dropped in
  another terminal). ziggity checks that each selected position still holds the
  same stash first, and if not, drops nothing and asks you to look again.
- Fixed a few memory errors that could only happen when the system runs out of
  memory, one of which could crash ziggity by freeing the same message twice.

## [0.68.0] - 2026-11-29

### Fixed
- ziggity no longer aborts with an integer overflow when the terminal is resized
  to a very narrow width. A short window between 10 and 19 columns wide tried to
  reserve a side column wider than the whole terminal, which underflowed the main
  panel's width. The side column is now capped to the terminal width, so the side
  panels fill it and the main panel is hidden until there is room for both.

## [0.67.0] - 2026-11-26

### Added
- Small and mobile terminals are now supported. ziggity renders down to a 10x9
  terminal, squashing unfocused side panels to their title bars when the window
  is short. On a narrow, tall terminal (a phone, for example) it switches to a
  stacked "portrait" layout: the side panels sit above the main panel instead of
  beside it. A new `portrait_mode` setting (`auto` default, or `always` /
  `never`) controls this; `auto` stacks when the width is 84 or less and the
  height is 46 or more. In the stacked layout `side_panel_width_percent` sets the
  side section's share of the height.

## [0.66.0] - 2026-11-21

### Changed
- AI settings are now grouped under an `ai.*` namespace (`ai.command`,
  `ai.commit.auto_title`, `ai.commit.auto_description`, `ai.commit.style_defaults`,
  plus the new `ai.commit.instructions` and `ai.pr.instructions` path settings).
  The old flat keys still work as aliases. The commit and PR instruction files
  are now opt-in and located by the config path: with the setting unset nothing
  is loaded (no implicit default location). A relative path resolves against the
  directory of the config file that set it (so `./commit-instructions.md` sits
  next to your `.ziggity.ini`, or next to a global `ZIGGITY_CONFIG`); an absolute
  path is used as-is. The previous automatic loading of
  `.ziggity/commit-instructions.md` / `.ziggity/pr-instructions.md` and the
  `~/.config/ziggity/` fallback are removed: set `ai.commit.instructions` /
  `ai.pr.instructions` to the file's path to use one.
- The `/` filter (Files, branches, commits, remotes, tags) now matches by
  substring by default, instead of a scattered subsequence. Each
  whitespace-separated term must appear as a run of characters, so typing `di`
  keeps `diff` but no longer `android-support`. Matching stays smart case:
  lowercase matches any case, and an uppercase letter makes that term
  case-sensitive. A new `filter_mode` setting (`substring` default, or `fuzzy`)
  restores the old scattered-subsequence matching.

### Added
- The Status panel's about screen now shows a support link
  (`https://ko-fi.com/simoarpe`) above the animation. It is clickable, as is the
  repository link next to it.
- The keybindings help overlay (`?`) now has a `/` search that highlights
  matches in place instead of hiding the rest. A footer shows the `/` prompt;
  type at least two characters to highlight every occurrence and jump to the
  first; `enter` or `n` jump to the next match and `N` to the previous (the
  current match is highlighted distinctly and briefly pops when you land on it);
  esc clears the search, and a second esc closes the overlay.
- `e` now opens your editor at the line you are looking at: the cursor line in
  the staging or patch view, or the top line of a focused Diff panel. All editor
  presets support it, and a custom `editor_command` can use a new `{{line}}`
  placeholder.
- The `/` name filter now works on the Tags tab and inside a remote's branches,
  not just on the Local tab. Press `/` and type to narrow the Tags list, or drill
  into a remote with `enter` and `/` to narrow its branches; enter accepts and
  esc clears, the same as for local branches. On the remotes list itself `/`
  reminds you to pick a remote first.

## [0.65.0] - 2026-11-20

### Fixed
- Clicking the Status panel no longer traps the mouse on it. Focusing the Status
  panel shows the about splash, and while it was up a click anywhere was
  swallowed, so you could select panel 1 with the mouse but never click to
  another panel. Clicks outside the Status panel now focus the panel they land
  on, as before.

## [0.64.0] - 2026-11-20

### Added
- Nix flake: `nix run github:simoarpe/ziggity` runs Ziggity without installing
  it, and `nix develop` gives contributors a shell with the pinned Zig version.
- Terminals that support the Program Status Protocol (OSC 7501), such as Rex,
  now show what Ziggity is doing on an unfocused tab: busy during a fetch, pull,
  push, rebase or AI generation, waiting when it needs credentials or a
  force-push confirmation, and failed while an error dialog is open.

## [0.63.0] - 2026-11-19

### Fixed
- The side-by-side and unified diffing view (`W`) now refreshes when its base
  branch moves. Comparing against a branch such as `master` and then pulling (or
  committing, or resetting) so that branch advances used to leave the view
  showing the diff against the old commit, because the cached diff was keyed by
  the branch name and the name had not changed. It now recomputes against where
  the base points now, so the comparison matches the current branches.

## [0.62.0] - 2026-11-15

### Fixed
- The text cursor now lands on the right column in the commit message editor (and
  the other input fields) when the text contains wide characters such as CJK. The
  caret, the horizontal scroll, and click-to-position are measured in display
  cells instead of bytes, so composing a message in Chinese, Japanese, or Korean
  no longer drifts the cursor off the text.
- Discarding a hunk with `d` in the side-by-side review of a working-tree file no
  longer closes the review. It stays open on the next change, matching how discard
  already worked from the staging view, and closes only when the file has no more
  changes.

## [0.61.0] - 2026-11-10

### Changed
- Build against Zig 0.17.1, up from 0.16.0. Building from source now needs Zig
  0.17.1 on your `PATH`.

## [0.60.0] - 2026-11-10

### Added
- A side-by-side review of the current diff: press `|` to open it full screen,
  the old file on the left and the new on the right with lines aligned, file line
  numbers down each side, and the changed words emphasized. `j`/`k`, the wheel,
  `PageUp`/`PageDown` and `Home`/`End` scroll, `J`/`K` (or `shift+↑`/`shift+↓`)
  jump to the next and previous change, landing its header at the top, and
  `space` recentres on the selected hunk; the current change is framed in a rounded panel
  titled with its hunk header, and that header stays pinned to the top while you
  scroll through the hunk. Clicking a line (or the frame) selects its hunk, and
  dragging over one column selects its text (the old file on the left, the new on
  the right, never both) and copies it to the clipboard on release, leaving out
  the line numbers and hunk headers.
  `d` discards the whole current hunk (offered only for changes that are not yet
  committed, so a working-tree file or the staging view, never a commit or a `W`
  comparison), `=` fills in the rest of the file around a single file's changes
  (every unchanged line shown, each change still its own boxed, navigable hunk),
  `^w` soft-wraps both columns kept line for line,
  `H`/`L` pan, and `esc` returns. A terminal too narrow for two columns falls
  back to the unified view. From the staging view, `|` reviews the active side
  and opens on the hunk the staging cursor is on, and `d` discards from that side.

### Fixed
- Emoji and other characters made of several code points (a base plus a
  variation selector, a zero-width-joiner sequence, a skin-tone modifier, or a
  flag) now render as one glyph in the diff panels and lists, instead of
  splitting apart and shifting the rest of the line.

## [0.59.0] - 2026-11-06

### Fixed
- A fetch or pull that fails because the remote replaced a branch with one
  nested under its old name (for example `topic` became `topic/part-1`, so git
  reports `cannot lock ref ... exists; cannot create ...`) no longer offers to
  delete a lock file that does not exist. Nothing is locked in that case: a
  stale remote-tracking ref is in the way. Ziggity now explains that and offers
  to run `git remote prune <remote>`, then re-runs the fetch or pull. It also
  skips the automatic lock retries for this error, since they could never
  succeed.

## [0.58.0] - 2026-11-05

### Fixed
- The Files panel no longer snaps the selection off a file you picked when the
  same path is listed twice. After `git rm`-ing a tracked file and recreating it,
  `git status` reports both a staged deletion and an untracked file at that path;
  selecting the untracked one and waiting for a background refresh used to jump
  the cursor onto the staged-deletion row, because the selection was restored by
  path alone. It now also matches the file's status, so it stays put.
- Selecting a very large file no longer makes the interface churn. While its
  (large) diff preview was loading, the background working-tree refresh fired on
  every fast spinner tick instead of the normal interval, so `git status` ran
  back to back and the file list was re-read and re-sorted constantly, which
  could make the selection feel jumpy and navigation laggy. The refresh now runs
  at its configured cadence whether or not a preview is loading, while the
  spinner still animates smoothly.

## [0.57.0] - 2026-11-04

### Fixed
- Scrolling a long diff (for example a single generated file with tens of
  thousands of lines) stays smooth instead of becoming clunky. The Diff panel
  used to rescan the whole diff every frame, both to find the first visible line
  and to measure the widest line for the horizontal-scroll clamp. Both are now
  cached by content, so a frame costs the same at the bottom of a huge diff as at
  the top, and a flood of scroll events no longer saturates the event loop (which
  was also stalling the file-list refresh). Measured on a 1.7 MB diff, draining a
  burst of scroll events dropped from about 1.6 s to about 0.5 s. The same cached
  index speeds up scrolling in the staging view and the commit-graph viewer.
- The Diff panel keeps its scroll position when you focus it to read and then
  move back to the list. It used to snap to the top every time focus crossed in
  or out of the panel, even though the same diff was still shown; it now resets
  only when the shown content actually changes (a different file, commit, or
  branch).
- Leaving the `W` diffing view no longer drops the Diff panel at a stale scroll
  position. After scrolling a long ref diff, exiting (or entering) diffing now
  resets the panel to the top, instead of opening the next preview clamped to a
  seemingly random offset.
- A slow or very large diff preview no longer freezes the file list. The
  background working-tree refresh used to pause while any preview was loading, so
  a heavy preview (for example diffing a branch against another ref in a large
  repository) could stall it and stop the Files panel from picking up changes.
  The refresh now runs independently of previews. The branch, commit-range, and
  directory diffs also load a bounded summary first and skip the full patch when
  it is enormous, the guard the single-commit preview already used.

## [0.56.0] - 2026-11-04

### Added
- A `collapse_status` setting shrinks the Status panel to a single title bar,
  like the other side panels, giving its rows to the Files, Branches, and
  Commits lists. The collapsed bar still shows repo, branch, and ahead/behind,
  and the panel expands back on its own during an operation, a merge, rebase, or
  bisect, an active diffing base, or while it is focused. Default off.
- The Branches and Commits panels now pick up history that moved outside
  ziggity (a commit, checkout, branch update, or fetch in another terminal)
  within a couple of seconds, instead of waiting for the slower working tree
  refresh. A new `external_change_interval_secs` setting tunes the cadence
  (default 2 seconds; set it to 0 to disable the check).

### Fixed
- The staging view now picks up edits made to the open file from outside
  ziggity. The diff used to stay frozen until you left and reopened the view;
  it now refreshes on the next background update and when the terminal regains
  focus, without moving your hunk cursor on a quiet refresh.

## [0.55.0] - 2026-10-30

### Added
- AI commit-message generation (`ctrl+g`) now works when rewording, amending, or
  editing a cherry-picked message, not only for a brand-new commit. It reads the
  relevant commit's own diff, so the generated subject and body describe the
  right changes.
- GitHub releases now carry curated notes from this changelog, so the releases
  page and the release Atom feed (`/releases.atom`) describe what changed in each
  version instead of showing only a compare link.
