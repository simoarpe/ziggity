# Keybindings

Press **`?`** in the app for the full, always current overlay. This page is
the written reference. Every binding is remappable, see
[configuration.md](configuration.md).

## The essentials

| Key | Action |
|---|---|
| `1`–`5` | Focus Status / Files / Branches / Commits / Stash (press again to cycle that panel's tabs) |
| `h` `l` / arrows | Move focus between side panels |
| `j` `k` / arrows | Move selection |
| `tab` | Focus the Diff panel (and back) |
| `z` | Maximize the Diff panel to full screen (`z` or `esc` to exit) |
| `\|` | Open the full-screen side-by-side review of the diff |
| `+` `_` | Cycle the focused side panel's size: normal, half, full |
| `[` `]` | Switch the focused panel's tabs (or staging side) |
| `enter` / `esc` | Inspect in the main panel / step back |
| `space` | Stage file · checkout branch · apply stash (by focus) |
| `c` · `a` · `d` · `D` | Commit · stage all · discard menu · discard all |
| `v` · `shift+arrows` · `*` | Start range · extend range · select branch commits |
| `i` · `ctrl+p` · `ctrl+l` | Rebase plan · custom patch · commit graph |
| `f` · `p` · `P` | Fetch · pull · push |
| `ctrl+z` · `@` · `?` · `q` | Undo · command log · help · quit |

## Full keybinding reference

- `q` / `ctrl+c`: quit
- `R`: refresh
- `?`: keybindings help overlay (`j` and `k` to scroll), opened to the
  section for the current panel. A footer shows the `/` search: press `/` and
  type at least two characters to highlight every match in place (the whole list
  stays visible), `enter` or `n` jump to the next match and `N` to the previous,
  esc clears the search, and a second esc closes the overlay
- `ctrl+z`: undo the last operation (reflog reset, after confirmation)
- `ctrl+r`: switch to a recently opened repository (see
  [comparison.md](comparison.md#jump-between-repositories))
- `u` in the Status panel: check for a newer ziggity release
- `ctrl+w`: toggle soft-wrapping of long lines in the diff panels (see
  [comparison.md](comparison.md#wrap-long-lines-on-demand))
- `@`: command log (recent git commands ziggity ran)
- `y`: copy the selection to the system clipboard. What it copies follows the
  focused panel: the file path (Files), a copy menu for the commit hash,
  subject or author (Commits), the branch, tag or remote branch name
  (Branches), the stash ref (Stash), or the whole diff (Diff panel). In a
  branch's commit drill it copies the commit's short hash.
- `o`: open the selected commit or branch on its remote host in the browser
  (GitHub, GitLab and Codeberg URL styles are handled)
- `W`: diffing mode. Marks the selected ref as the base; select another to
  diff, `W` again for options (invert, switch the dots, arbitrary ref, exit;
  esc also exits). While it is on, the Status panel shows a diamond-marked
  banner naming the base, with the `esc` exit reminder
- mouse: click a panel to focus; wheel to navigate and scroll; drag over the
  diff, one column of the side-by-side review, or a dialog to select and copy text
- `/`: filter files by path live; enter accepts; esc clears
- `` ` ``: toggle the directory tree view, in the Files panel **and** in a
  commit's or branch's file list. `enter` collapses or expands the folder
  under the cursor; `space` stages a whole directory (Files) or adds it to
  the custom patch (commit files); the `/` root nests everything and diffs
  all changes when selected
- `ctrl+b`: files status filter menu
- `j` / `k` or arrows: move selection · `h` / `l` or arrows: cycle side
  panels
- `H` / `L`: scroll the focused panel left and right (diff, or a list wider
  than the panel)
- `tab`: focus the Diff panel from any side panel (press again to return).
  Over a working tree file, `enter` there opens its staging view (the panel
  title and footer show the hint)
- `z`: maximize the Diff panel to full screen; the side panels hide and the
  diff fills the terminal; press `z` again or `esc` to restore the layout. The
  main panel is a special case handled only by `z`, never by `+`/`_`
- `|`: open the full-screen side-by-side review of the current diff (old file
  left, new file right, lines aligned, file line numbers down each side, changed
  words emphasized). Inside it `j`/`k` (or `PageUp`/`PageDown`, `Home`/`End`)
  scroll, `J`/`K` jump to the next/previous change, bringing its header to the top
  (the current change is framed in a rounded panel titled with its hunk header,
  and that header stays pinned while you scroll the hunk), `space` recentres on
  the selected hunk after you scroll away, `d` discards the whole current hunk, `=`
  fills in the rest of a single file around its changes (each change stays its own
  boxed hunk), `^w` soft-wraps both columns kept line for line, `H`/`L` pan, and
  `esc` returns. A terminal too narrow for two columns falls back to the unified view (see
  [configuration.md](configuration.md#side-by-side-review-))
- `+` / `_`: cycle the focused **side** panel's screen mode. `+` grows it
  (normal to half to full), `_` shrinks it back. In half the focused side panel
  takes about half the column with the rest still visible; in full it fills the
  whole terminal. `esc` is deliberately left out of this, so it keeps its
  single meaning of stepping back out of drilled-in panels and selections. The
  current mode shows as a `[half]`/`[full]` badge in the footer
- `1`–`5`: focus status / files / branches / commits / stash; pressing the
  number of the already-focused panel cycles its tabs (so `3` walks
  Local/Remotes/Tags), the same way `]` does. Turn this off with
  `switch_tabs_with_panel_keys = false`.
- `[` / `]`: switch panel tabs (Files/Worktrees/Submodules ·
  Local/Remotes/Tags · Commits/Reflog) or the staging side
- `enter`: inspect in the main panel; on a commit, drill into its changed
  files; on a file, open the staging view
- `enter` on a file, untracked ones included, opens the staging view: `j` and
  `k` by line, `J` and `K` (or shift+arrows) jump to the next/previous hunk,
  `v` range, `space` stage the line(s) or hunk, `d` discard the line(s) or hunk
  instead, `[` and `]` switch side, `\` split view, `|` side-by-side review of
  the active side, `c` and `A` commit or amend, `esc` back
- `space`: stage or unstage a file · checkout a branch · apply a stash (by
  focus)
- `e`: open the file under view in your editor (Files, a commit's files, the
  staging or patch view, or a working tree file's diff; from the staging or
  patch view and a focused Diff panel it opens at the line you are on; see
  [Editor](configuration.md#editor-e))
- `/` (Branches, Local; Tags; or inside a remote's branches after drilling in
  with `enter`): filter the list by name live; enter accepts, esc clears. On the
  remotes list it asks you to pick a remote first.
- `n`: new branch from HEAD (Branches, Local)
- `c`: checkout a branch or ref by name (switches to a local name, tracks a
  remote one, detaches onto a tag or commit, and `-` returns to the previous
  branch)
- `R`: rename the selected local branch (refresh elsewhere)
- `f`: fast forward the selected local branch (fetch elsewhere)
- `d`: delete the selected local branch, or every branch in a range. It
  always asks first, and says so when the branch has commits found nowhere
  else. A branch checked out in another worktree offers to remove or detach
  that worktree first.
- `M` / `r`: merge the selected branch / rebase the current branch onto it
- `g` / `F` (Branches Local): reset to the branch / force checkout
- `T` / `N` (Branches Local): tag the branch / move its commits to a new
  branch
- `G` / `s` (Branches Local): open the branch's pull/merge request if it has
  one, otherwise the create page / branch sort menu
- `y` (Branches/Tags): copy the branch, tag or remote branch name to the
  clipboard (the commit's short hash while drilled into a branch's commits)
- `enter` then `c` / `V` / `C` (Branches, Local or Remotes): drill into a
  branch's commits, then copy a commit for cherry-pick / paste / clear, so you
  can cherry-pick a commit from another branch onto the current one. `V` opens a
  menu: plain paste, paste and edit the message, or paste without committing
- `V` (Branches Local): once commits are copied (here or in the Commits panel),
  paste them onto the selected branch from the branch list; a non-current branch
  is checked out first (the menu names the target). The footer shows the hint
  only while something is copied
- `space` (Remotes/Tags): check out the remote branch or tag
- `n` / `P` / `g` / `d` (Tags): new tag / push to a remote / reset onto it /
  delete
- `g` / `t` (Commits): reset menu / revert
- `x` (Commits): verify the selected commit's GPG signature (result in a
  dialog)
- `space` / `n` / `N` (Commits/Reflog): checkout (detached) / branch from it
  / move commits to a new branch
- `T` / `a` (Commits): tag the commit / edit its metadata (author name & email,
  committer name & email, author date, committer date, or both dates at once)
- `y` / `C`: copy menu / clear the cherry pick selection
- `c` / `V` (Commits): copy the commit for cherry-pick / paste. `V` opens a
  menu: plain paste onto HEAD, paste and edit the message (folds the copied
  commits into one new commit you reword), or paste without committing
  (`--no-commit`)
- `i` (Commits): interactive rebase plan editor
- `ctrl+l` (Commits): commit graph viewer (`j` and `k` move, `@` HEAD, `p`
  first parent, `H` and `L` pan, `a` toggle all branches, `y` copy,
  `enter` jump, `esc` close; mouse scroll, drag and click)
- `G` (Commits): open the current branch's pull/merge request if it has one,
  otherwise the create page (GitHub, GitLab, Codeberg, Bitbucket) · `B`: mark a
  `rebase --onto` base
- `W`: diff the selected commit or branch against another marked ref
- `/` (Commits): filter the log · `b` (Commits): bisect menu
- `ctrl+p`: custom patch menu; `space` in a commit's files adds a file to the
  patch
- `a`: stage all (or unstage all) · `s` (Files): stash menu
- `d` / `D`: discard menu for the file / discard all (confirmed)
- `c` · `w` (Files): commit · commit `--no-verify`
- `ctrl+g` (commit dialog): generate (or regenerate) the focused field, subject or
  body. For a new commit it reads the staged diff; when rewording, amending, or
  editing a cherry-picked message it reads that commit's own diff instead. Only
  available when `ai.command` is configured (see
  [Configuration](configuration.md))
- `ctrl+g` (Branches / Commits panels): open the "AI generate" menu to draft a
  pull request description (title + markdown body) from the selected branch
  (against a base you pick) or commit. The result opens in a preview you copy
  from (`y` body, `t` title, `a` both, or drag to select and release to copy;
  the wheel scrolls while you drag, so a selection can run past one screen),
  regenerate with `r`, change the base with `b` (branch), and scroll with `j`/`k`.
  The result is kept for the session,
  so reopening the same source shows it without regenerating. Only when
  `ai.command` is set; style is customizable via `ai.pr.instructions` (see
  [Configuration](configuration.md))
- `i` / `y` / `ctrl+f` (Files): ignore or exclude the file (a menu: add to the
  shared `.gitignore`, or to the local, uncommitted `.git/info/exclude`) / copy
  path / make a `fixup!`
- `r` (Stash): rename the selected stash
- `e` / `x` / `u` (Remotes): edit URL / remove remote / set upstream
- `m`: merge and rebase actions (continue, amend and continue, abort) while
  one is in progress, available from any panel, so you never have to switch
  to Files to continue or abort. Continue is refused (with a hint) until every
  conflict is resolved and staged
- Conflicted files (Files panel): `enter` opens the per-conflict resolver (`o` /
  `t` take ours / theirs, `b` / `B` keep both with ours or theirs first, `u`
  undo). `space` opens a menu with every
  way to resolve the file: resolve conflicts one by one (the same per-conflict
  resolver), take ours / theirs for the whole file, **edit in your editor**
  (ziggity re-reads the file when the editor closes and stages it automatically
  once the markers are gone), and **mark as resolved**, which stages the file
  as it is now (`git add`) — the deliberate "accept as-is" choice, so it stages
  even with conflict markers still present
- `f` / `p` / `P`: fetch / pull / push. `fetch` follows your git `fetch.prune`
  config by default; set `fetch_prune_mode = on` (or `off`) to always (or never)
  prune deleted remote branches. `pull` follows your git `pull.rebase` config by
  default; set `pull_mode = menu` to pick merge/rebase/fast-forward, or reset the
  branch to its upstream (discarding local commits and changes), when a pull has
  local commits to integrate (see [Configuration](configuration.md))
- `esc`: step back one level (deselect, clear a filter, exit diffing, cancel
  a prompt, leave a panel); never quits, only `q` does

## Cycle Tabs with the Panel Key

The Branches, Files and Commits panels each have tabs (`[` and `]` switch
them). You can also walk those tabs with the panel's own number key: press it
once to focus the panel, then press it again to move to the next tab. So `3`
goes Branches, then Local, Remotes, Tags; `4` goes Commits, then Reflog and
Divergence; `2` walks Files, Worktrees and Submodules. The key still jumps
straight to the panel from anywhere else, so nothing is lost. It is on by
default and can be turned off with `switch_tabs_with_panel_keys = false`.

<p align="center">
  <img src="assets/ziggity-tabs.gif" alt="Pressing a panel number key repeatedly cycles its tabs" width="900">
</p>

<p align="center"><i>Pressing 3 repeatedly walks Local, Remotes and Tags; 4 walks Commits, Reflog and Divergence.</i></p>
