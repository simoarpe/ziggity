const std = @import("std");
const model = @import("model.zig");
const textmatch = @import("textmatch.zig");

pub const Binding = struct {
    codepoint: u21,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,

    pub fn matches(self: Binding, key: anytype) bool {
        return key.matches(self.codepoint, .{
            .ctrl = self.ctrl,
            .alt = self.alt,
            .shift = self.shift,
        });
    }

    /// Render the binding as a human-readable key for prose messages, e.g. "r",
    /// "ctrl+r" or "shift+T". Writes into `buf` (16 bytes is always enough) and
    /// returns the written slice. Used so messages that name a key stay correct
    /// when the binding is remapped, instead of hard-coding the default.
    pub fn label(self: Binding, buf: []u8) []const u8 {
        var i: usize = 0;
        inline for (.{ .{ self.ctrl, "ctrl+" }, .{ self.alt, "alt+" }, .{ self.shift, "shift+" } }) |pair| {
            if (pair[0] and i + pair[1].len <= buf.len) {
                @memcpy(buf[i..][0..pair[1].len], pair[1]);
                i += pair[1].len;
            }
        }
        i += std.unicode.utf8Encode(self.codepoint, buf[i..]) catch 0;
        return buf[0..i];
    }
};

pub const KeyMap = struct {
    quit: Binding = .{ .codepoint = 'q' },
    quit_ctrl: Binding = .{ .codepoint = 'c', .ctrl = true },
    refresh: Binding = .{ .codepoint = 'R' },
    command_log: Binding = .{ .codepoint = '@' },
    help: Binding = .{ .codepoint = '?' },
    undo: Binding = .{ .codepoint = 'z', .ctrl = true },
    // `y` yanks the selected item to the system clipboard, everywhere: the
    // Files panel handles it as `copy_file_info` and the Commits panel as
    // `copy_commit_attr` (each in their own switch arm), while the Branches,
    // Stash, Main and commit-graph views fall through to this shared copy.
    copy_clipboard: Binding = .{ .codepoint = 'y' },
    open_browser: Binding = .{ .codepoint = 'o' },
    diff_mark: Binding = .{ .codepoint = 'W' },
    patch_menu: Binding = .{ .codepoint = 'p', .ctrl = true },
    up: Binding = .{ .codepoint = 'k' },
    down: Binding = .{ .codepoint = 'j' },
    left: Binding = .{ .codepoint = 'h' },
    right: Binding = .{ .codepoint = 'l' },
    scroll_left: Binding = .{ .codepoint = 'H' },
    scroll_right: Binding = .{ .codepoint = 'L' },
    select: Binding = .{ .codepoint = ' ' },
    enter: Binding = .{ .codepoint = 0x0d },
    escape: Binding = .{ .codepoint = 0x1b },
    backspace: Binding = .{ .codepoint = 0x7f },
    stage_all: Binding = .{ .codepoint = 'a' },
    edit_file: Binding = .{ .codepoint = 'e' },
    file_filter: Binding = .{ .codepoint = '/' },
    toggle_tree: Binding = .{ .codepoint = '`' },
    staging_split: Binding = .{ .codepoint = '\\' },
    // Open the full-screen side-by-side review of the current diff.
    diff_layout_toggle: Binding = .{ .codepoint = '|' },
    toggle_fullscreen: Binding = .{ .codepoint = 'z' },
    // Screen-mode cycle for the focused panel: normal -> half
    // (enlarged) -> full (fills the terminal), and back.
    screen_mode_next: Binding = .{ .codepoint = '+' },
    screen_mode_prev: Binding = .{ .codepoint = '_' },
    open_status_filter: Binding = .{ .codepoint = 'b', .ctrl = true },
    discard: Binding = .{ .codepoint = 'd' },
    discard_all: Binding = .{ .codepoint = 'D' },
    commit: Binding = .{ .codepoint = 'c' },
    amend: Binding = .{ .codepoint = 'A' },
    cherry_pick: Binding = .{ .codepoint = 'c' },
    reset_cherry_pick: Binding = .{ .codepoint = 'C' },
    tag_commit: Binding = .{ .codepoint = 'T' },
    open_pull_request: Binding = .{ .codepoint = 'G' },
    move_to_new_branch: Binding = .{ .codepoint = 'N' },
    copy_commit_attr: Binding = .{ .codepoint = 'y' },
    amend_attribute: Binding = .{ .codepoint = 'a' },
    interactive_rebase: Binding = .{ .codepoint = 'i' },
    log_menu: Binding = .{ .codepoint = 'l', .ctrl = true },
    // Open the recent-repositories switcher: jump to another repo opened earlier
    // in this or a past session, without restarting.
    recent_repos: Binding = .{ .codepoint = 'r', .ctrl = true },
    /// In the Status panel: look for a newer ziggity release now.
    check_for_update: Binding = .{ .codepoint = 'u' },
    // Toggle soft-wrapping of long lines in the diff panels (session-wide).
    toggle_wrap: Binding = .{ .codepoint = 'w', .ctrl = true },
    // Open the AI-generate menu on the Branches/Commits panels (PR description).
    // Only acts when `ai_command` is set. Mirrors the commit dialog's ctrl+g.
    ai_generate: Binding = .{ .codepoint = 'g', .ctrl = true },
    // In the staging view: jump the cursor to the next / previous hunk header.
    // shift+down / shift+up trigger these too (see the key handler).
    staging_next_hunk: Binding = .{ .codepoint = 'J' },
    staging_prev_hunk: Binding = .{ .codepoint = 'K' },
    // In the commit-graph viewer: jump the cursor to the current commit's first parent.
    graph_first_parent: Binding = .{ .codepoint = 'p' },
    // In the commit-graph viewer: jump the cursor to the current commit (HEAD).
    // `@` is git's own shorthand for HEAD.
    graph_goto_head: Binding = .{ .codepoint = '@' },
    force_checkout: Binding = .{ .codepoint = 'F' },
    branch_sort: Binding = .{ .codepoint = 's' },
    ignore_file: Binding = .{ .codepoint = 'i' },
    commit_no_verify: Binding = .{ .codepoint = 'w' },
    copy_file_info: Binding = .{ .codepoint = 'y' },
    stash_rename: Binding = .{ .codepoint = 'r' },
    find_fixup_base: Binding = .{ .codepoint = 'f', .ctrl = true },
    conflict_menu: Binding = .{ .codepoint = 'm' },
    stash_create: Binding = .{ .codepoint = 's' },
    new_branch: Binding = .{ .codepoint = 'n' },
    worktree_from_branch: Binding = .{ .codepoint = 'w' },
    checkout_by_name: Binding = .{ .codepoint = 'c' },
    merge: Binding = .{ .codepoint = 'M' },
    rebase: Binding = .{ .codepoint = 'r' },
    rename: Binding = .{ .codepoint = 'R' },
    fast_forward: Binding = .{ .codepoint = 'f' },
    edit_remote: Binding = .{ .codepoint = 'e' },
    remove_remote: Binding = .{ .codepoint = 'x' },
    set_upstream: Binding = .{ .codepoint = 'u' },
    reset: Binding = .{ .codepoint = 'g' },
    revert: Binding = .{ .codepoint = 't' },
    range_select: Binding = .{ .codepoint = 'v' },
    paste_commits: Binding = .{ .codepoint = 'V' },
    select_branch_commits: Binding = .{ .codepoint = '*' },
    commit_drop: Binding = .{ .codepoint = 'd' },
    commit_squash: Binding = .{ .codepoint = 's' },
    commit_fixup: Binding = .{ .codepoint = 'f' },
    commit_edit: Binding = .{ .codepoint = 'e' },
    commit_reword: Binding = .{ .codepoint = 'r' },
    commit_move_down: Binding = .{ .codepoint = 'j', .ctrl = true },
    commit_move_up: Binding = .{ .codepoint = 'k', .ctrl = true },
    commit_create_fixup: Binding = .{ .codepoint = 'F' },
    commit_autosquash: Binding = .{ .codepoint = 'S' },
    commit_mark_base: Binding = .{ .codepoint = 'B' },
    verify_commit: Binding = .{ .codepoint = 'x' },
    bisect: Binding = .{ .codepoint = 'b' },
    fetch: Binding = .{ .codepoint = 'f' },
    pull: Binding = .{ .codepoint = 'p' },
    push: Binding = .{ .codepoint = 'P' },
    stash_apply: Binding = .{ .codepoint = ' ' },
    stash_pop: Binding = .{ .codepoint = 'g' },
    stash_drop: Binding = .{ .codepoint = 'd' },
    stash_create_patch: Binding = .{ .codepoint = 'w' },
    status_panel: Binding = .{ .codepoint = '1' },
    files_panel: Binding = .{ .codepoint = '2' },
    branches_panel: Binding = .{ .codepoint = '3' },
    commits_panel: Binding = .{ .codepoint = '4' },
    stash_panel: Binding = .{ .codepoint = '5' },
    prev_tab: Binding = .{ .codepoint = '[' },
    next_tab: Binding = .{ .codepoint = ']' },
};

/// Terminal color indices (0-255) for UI elements, set via `color.<name>` in
/// the config. Defaults match the built-in palette.
pub const Theme = struct {
    /// Background of the selected row in the focused panel: a soft muted blue
    /// (256-colour 24) rather than the harsh pure ANSI blue (4).
    selected_bg: u8 = 24,
    /// Background of the selected row in a panel that does NOT have focus, so
    /// the selection stays visible (dimmer than `selected_bg`).
    inactive_selected_bg: u8 = 8,
    /// Foreground for text that would be hard to read on `selected_bg` — the
    /// unstaged red of a filename is illegible on blue, so on the selected row it
    /// is drawn in this legible colour instead (bright white by default). The
    /// status letters and other rows keep their normal colours.
    selected_fg: u8 = 15,
    // Greens use the standard ANSI slot (2) rather than the bright one (10):
    // terminal themes paint standard green tastefully, whereas bright green is
    // often a harsh neon on default palettes.
    active: u8 = 2,
    inactive_border: u8 = 8,
    muted: u8 = 8,
    title: u8 = 7,
    accent: u8 = 14,
    staged: u8 = 2,
    unstaged: u8 = 9,
    warning: u8 = 11,
    added: u8 = 2,
    removed: u8 = 9,
    /// Backgrounds for the changed words inside a diff line (word-level
    /// highlight): a dark green behind added words, a dark red behind removed
    /// ones, so just the part that changed stands out over the line's colour.
    word_add_bg: u8 = 22,
    word_del_bg: u8 = 52,
    hunk: u8 = 14,
    header: u8 = 13,
    /// Commit short hashes in the log (the classic `git log --oneline` yellow).
    hash: u8 = 3,
    /// A tag's annotation/subject shown beside its name in the Tags list.
    tag: u8 = 3,
    /// Footer (bottom bar) keybinding hints: the key is highlighted in
    /// `footer_key`, its description shown in `footer`.
    footer: u8 = 12,
    footer_key: u8 = 14,
};

/// A user-defined shell command bound to a key (`command.<key>` in config).
/// Stored in a fixed buffer so Config needs no allocation or teardown.
pub const CustomCommand = struct {
    binding: Binding,
    buf: [256]u8 = undefined,
    len: usize = 0,

    pub fn command(self: *const CustomCommand) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const max_custom_commands = 16;

/// The repository's own config file, inside its git directory (see `Config.load`).
pub const repo_config_name = "ziggity.ini";
/// Where that file used to live, in the working tree root. No longer read.
pub const legacy_repo_config_name = ".ziggity.ini";

/// A fixed-capacity string, so config needs no allocation or teardown.
fn FixedStr(comptime cap: usize) type {
    return struct {
        buf: [cap]u8 = undefined,
        len: usize = 0,
        const Self = @This();
        pub fn get(self: *const Self) []const u8 {
            return self.buf[0..self.len];
        }
        pub fn set(self: *Self, v: []const u8) void {
            const n = @min(v.len, cap);
            @memcpy(self.buf[0..n], v[0..n]);
            self.len = n;
        }
    };
}

/// How a file is opened in an editor (`e` in the Files panel). All empty/null by
/// default, which makes Ziggity auto-detect the editor (see `editor.zig`).
pub const EditorConfig = struct {
    /// `editor_preset`: a named built-in preset (vim, nvim, vscode, …).
    preset: FixedStr(32) = .{},
    /// `editor_command`: an explicit command template, with `{{filename}}`.
    command: FixedStr(256) = .{},
    /// `editor_in_terminal`: force suspend-and-resume (true) or just-launch
    /// (false), overriding the preset/auto default. Null = use the default.
    in_terminal: ?bool = null,
};

/// When the operation result dialog appears after a git action.
/// `on_error` (default): silent on success, dialog on failure.
pub const ResultDialog = enum { on_error, always, never };

/// Default staging-view layout. `off` = always single, `on` = always split,
/// `auto` = single for a file with changes on one side only, split for a file
/// with both staged and unstaged changes.
pub const StagingSplitMode = enum { off, on, auto };

/// Whether a custom shell command's output pops a dialog (`show`, the default,
/// since custom commands are usually run to read output) or follows
/// `result_dialog` like any other action (`silent`).
pub const CommandOutput = enum { show, silent };

/// Per-action toggles to skip the confirm-before prompt for destructive
/// actions. Field names match the `Confirmation` enum tags in app.zig so the
/// lookup is a direct `@field`. Most default to false (confirmations stay on).
/// The few at the end default to true: ziggity has always run those actions
/// without asking, so their prompt is opt-in (`skip_confirm.<name> = false`).
/// Set via `skip_confirm.<name> = true|false` in the config.
pub const ConfirmSkips = struct {
    discard_all: bool = false,
    amend: bool = false,
    merge_branch: bool = false,
    rebase_branch: bool = false,
    delete_tag: bool = false,
    force_tag: bool = false,
    force_checkout: bool = false,
    checkout_ref: bool = false,
    delete_remote_branch: bool = false,
    remove_worktree: bool = false,
    remove_submodule: bool = false,
    remove_remote: bool = false,
    merge_remote: bool = false,
    rebase_remote: bool = false,
    undo: bool = false,
    force_push: bool = false,
    force_push_plain: bool = false,
    /// Confirm before `d` drops a commit, or `s` squashes one into the commit
    /// below. Both rewrite history; on by default.
    drop_commit: bool = false,
    squash_commit: bool = false,
    /// Field exists so `shouldSkipConfirm`'s comptime lookup covers every
    /// Confirmation tag; the lock-recovery prompt is never auto-skipped.
    delete_index_lock: bool = false,
    /// As above: the stale remote-tracking ref prompt (offering `git remote
    /// prune`) is never auto-skipped.
    prune_remote_refs: bool = false,
    /// When set, switching the custom patch to another commit discards the old
    /// patch without asking.
    reset_patch: bool = false,
    /// Field exists so `shouldSkipConfirm`'s comptime lookup covers every
    /// Confirmation tag; the dead recent-repo prompt is never auto-skipped.
    remove_recent_repo: bool = false,
    /// Skip the confirmation before the pull menu's "Reset to remote" hard reset.
    /// Off by default: it discards local commits, so it asks first.
    pull_reset_upstream: bool = false,
    /// Skip the prompt before `d` deletes a local branch that is fully merged:
    /// every commit of it is also on HEAD, on its upstream, or on a main
    /// branch, so only the branch itself goes. Off by default.
    delete_fully_merged_branch: bool = false,
    /// Skip the prompt before `d` deletes any local branch, fully merged or
    /// not. For a branch that is not fully merged that loses the commits found
    /// nowhere else, so this is the flag to leave off when only the routine
    /// question should go. Off by default.
    delete_branch: bool = false,
    /// Skip the prompt before removing, with `--force`, a worktree that has
    /// modified or untracked files, or submodules. Off by default: those files
    /// are deleted with the worktree.
    force_remove_worktree: bool = false,

    // Opt-in prompts: these default to true (no prompt), matching how ziggity
    // has always behaved. Set one to false to be asked first.

    /// `d` in the staging view (the selected lines or hunk) or in the
    /// side-by-side review (the current hunk). The change is gone for good:
    /// git keeps no copy of uncommitted working-tree edits.
    discard_selection: bool = true,
    /// `d` on the Stash panel (the selected entry, or a range). Only dropping
    /// asks; applying, popping, and every way of creating a stash (including
    /// the one that keeps the changes in the working tree) never do.
    drop_stash: bool = true,
    /// A hard reset from the reset menu, asked only when the working tree or
    /// index holds changes the reset would throw away (untracked files are
    /// left alone by the reset, so they do not count).
    reset_hard: bool = true,
};

pub const Config = struct {
    side_panel_width_percent: u8 = 34,
    /// Panel orientation on small terminals. `auto` (default) stacks the side
    /// panels above the main panel when the terminal is narrow and tall
    /// (phone-like: width <= 84 and height >= 46), and keeps them side by side
    /// otherwise. `always` forces the stacked layout, `never` keeps side by side.
    /// In the stacked layout `side_panel_width_percent` sets the side section's
    /// share of the height instead of the width.
    portrait_mode: model.PortraitMode = .auto,
    diff_context: u8 = 3,
    /// The commit-summary character count at which the counter in the commit /
    /// reword dialog turns red (it is otherwise the warning colour). Default 50
    /// (the git subject-length convention). 0 disables it — the count then
    /// stays the warning colour at any length.
    commit_summary_limit: u16 = 50,
    /// Column of the soft vertical guide drawn in the commit / reword message
    /// body. Default 72 (the git body-wrap convention). 0 disables the guide.
    commit_body_guide: u16 = 72,
    /// Colour the Conventional-Commits prefix (`type(scope)!:`) in the commit
    /// list — type in accent, scope muted, breaking `!` in the removed colour.
    highlight_conventional_commits: bool = true,
    /// In a changed `-`/`+` line pair, emphasize (bold) just the words that
    /// differ, delta/GitHub style, on top of the line-level colour. Disable for
    /// plain whole-line diff colouring.
    highlight_word_diff: bool = true,
    /// Soft-wrap long lines in the diff panels to the view width instead of
    /// truncating them (so prose/markdown paragraphs stay fully visible rather
    /// than running off the right edge). This is the initial state; `ctrl+w`
    /// toggles it at runtime for the session. When off, long lines truncate and
    /// `H`/`L` pan horizontally.
    wrap_diff: bool = false,
    /// Pressing a panel's number key (1-5) while that panel is already focused
    /// cycles to its next tab, so `3` walks Local -> Remotes -> Tags, `4` walks
    /// Commits -> Reflog -> Divergence, and `2` walks Files -> Worktrees ->
    /// Submodules — the same keys still jump to the panel from elsewhere. Disable
    /// to make a number key only ever focus its panel.
    switch_tabs_with_panel_keys: bool = true,
    /// Open the file lists (the working-tree Files panel and a commit's or
    /// branch's changed files) in directory-tree mode instead of a flat list,
    /// so you don't have to press `` ` `` on every launch. This is the initial
    /// state; `` ` `` still toggles it at runtime for the session.
    show_file_tree: bool = false,
    /// Show each local branch's pull/merge request status in the Branches panel,
    /// fetched in the background via the host CLI (`gh` for GitHub, `glab` for
    /// GitLab). On by default: it activates automatically when the CLI is
    /// installed and authenticated and the remote is GitHub/GitLab, and stays
    /// silent otherwise (no tool, unsupported host, or not logged in). Set false
    /// to disable the background lookup entirely.
    pr_status: bool = true,
    /// Run the repo's `prepare-commit-msg` hook when the commit dialog opens and
    /// seed the message fields from its output (e.g. a branch-derived ticket
    /// prefix). Matches interactive git; disable to skip the hook at open time.
    prepare_commit_msg_hook: bool = true,
    /// AI-assisted commit authoring. `ai_command` is a shell command that reads
    /// a prompt on stdin and prints a completion on stdout (e.g. `pi -p`, `llm`,
    /// `ollama run <model>`). AI features are exposed only when this is
    /// non-empty; ziggity never handles the provider or key itself, it just runs
    /// the command. The two flags start automatic generation when the commit
    /// dialog opens; manual generation (ctrl+g) is always available once
    /// `ai_command` is set, regardless of these.
    ai_command: FixedStr(256) = .{},
    auto_generate_commit_title: bool = false,
    auto_generate_commit_description: bool = false,
    /// Include ziggity's built-in soft commit-style guidance in the AI prompts:
    /// for the subject, imperative mood, no trailing period, and following your
    /// recent-commit conventions; for the body, don't restate the subject and
    /// explain the motivation rather than the diff. Default true. Set false to let
    /// a commit-instructions file (or the model) own the style entirely. The hard
    /// output format and the `commit_summary_limit` / `commit_body_guide` lengths
    /// always apply either way. See docs for the commit-instructions file.
    ai_commit_style_defaults: bool = true,
    /// Path to the commit-instructions file, a prompt fragment appended to the AI
    /// commit prompt (shared / `# Title` / `# Body` sections). Opt-in: **unset
    /// loads nothing** (no implicit default location). A relative path resolves
    /// against the directory of the config file that set it (so a path next to
    /// the repository's `.git/ziggity.ini`, or next to a global `ZIGGITY_CONFIG`,
    /// just works); an absolute path is used as-is. Stored already resolved. A
    /// common choice is `./commit-instructions.md` beside the config.
    ai_commit_instructions: FixedStr(1024) = .{},
    /// Path to the pull-request instructions file, like `ai_commit_instructions`
    /// but for generated PR titles/descriptions. Opt-in: unset loads nothing.
    ai_pr_instructions: FixedStr(1024) = .{},
    /// When amending (`A`), open the message editor prefilled with the last
    /// commit's message so you can reword it while folding in the staged
    /// changes. Default false keeps the classic amend that reuses the message
    /// untouched (after a confirmation). Rewording a commit on its own is always
    /// available with `r` on the Commits tab.
    reword_on_amend: bool = false,
    /// Accordion mode: when true, the focused side-panel list grows to
    /// `expanded_side_panel_weight` while the others shrink. Default off.
    expand_focused_side_panel: bool = false,
    expanded_side_panel_weight: u8 = 2,
    /// Collapse the Status panel to a single title bar, like the other side
    /// panels, so its rows go to the Files/Branches/Commits lists. The collapsed
    /// bar still shows repo, branch, and ahead/behind, and the panel springs back
    /// to full size on its own whenever it carries something you should not miss:
    /// a running operation, a merge/rebase/bisect state, an active diffing base,
    /// or when you focus it. Default off.
    collapse_status: bool = false,
    /// Default staging-view layout: `off`, `on`, or `auto` (the default — split
    /// only when a file has both staged and unstaged changes). `\` toggles the
    /// view at runtime; see README for the full remember-vs-reset behavior.
    staging_split: StagingSplitMode = .auto,
    result_dialog: ResultDialog = .on_error,
    command_output: CommandOutput = .show,
    /// Seconds between idle background working-tree refreshes (`git status` off
    /// the UI thread). On a large repo a tighter interval makes git status
    /// thrash, so the default is a relaxed 10s. 0 disables the periodic refresh
    /// (it still refreshes after operations and on focus).
    refresh_interval_secs: u16 = 10,
    /// Seconds between quiet background `git fetch`es, so "commits to pull" (the
    /// inbound arrow / behind count) updates on its own — ahead/behind is measured
    /// against the remote-tracking ref, which only advances on a fetch. Fails
    /// silently if the remote needs credentials (it never prompts). `0` disables
    /// the background fetch entirely.
    fetch_interval_secs: u16 = 60,
    /// Seconds between cheap external-change checks. A fingerprint of all refs
    /// (via `git show-ref`, which does not scan the working tree) is polled on
    /// this tighter cadence, and a full refresh fires only when it changes, so an
    /// external commit, checkout, branch update, or fetch result shows up in the
    /// Branches and Commits panels within a couple of seconds instead of waiting
    /// out `refresh_interval_secs`. `0` disables the poll (history still refreshes
    /// on the slower working-tree cadence, after operations, and on focus).
    external_change_interval_secs: u16 = 2,
    /// Look for a newer ziggity release once everything has loaded, and show a
    /// badge on the main panel when there is one. Only ever a notice, and silent
    /// when offline.
    update_check: bool = true,
    /// Local Branches panel ordering: `date` (default), `recency`, or `alphabetical`.
    branch_sort_order: model.BranchSortOrder = .date,
    /// Files panel ordering: `name` (default, by path — a file keeps its place as
    /// its status changes, so staging a long list never scrambles the cursor) or
    /// `status` (grouped: staged, then unstaged, then untracked, then by path).
    file_sort_order: model.FileSortOrder = .name,
    /// Inline commit graph in the Commits panel: `on` (default, always drawn),
    /// `focused` (only while the Commits panel is focused), or `off`.
    commit_graph: model.CommitGraphMode = .on,
    /// Initial scope of the `ctrl+l` commit-graph viewer: `current` (default —
    /// the current branch and its upstream) or `all` (every branch). `a` toggles
    /// it live; this sets which scope it opens with.
    commit_graph_scope: model.CommitGraphScope = .current,
    /// Whether `fetch` (`f`) prunes deleted remote-tracking branches: `git`
    /// (default) defers to your git `fetch.prune` config; `on` always prunes
    /// (`--prune`); `off` never does (`--no-prune`). Applies to the manual fetch,
    /// per-remote fetch, and the background auto-fetch alike.
    fetch_prune_mode: model.FetchPruneMode = .git,
    /// How `pull` behaves: `git` (default) runs `git pull`, honouring your git
    /// `pull.rebase` config; `menu` opens a menu to pick merge / rebase /
    /// fast-forward-only for each pull.
    pull_mode: model.PullMode = .git,
    /// How the live `/` name filter (Files, branches, commits, remotes, tags)
    /// matches: `substring` (default) requires each whitespace-separated term to
    /// appear as a contiguous run, so `di` keeps `diff` but not `android`;
    /// `fuzzy` matches characters in order but not necessarily adjacent, so `di`
    /// also keeps `android`. Both are smart case.
    filter_mode: textmatch.FilterMode = .substring,
    /// HEAD log ordering: `date` (default — git's native reverse-chronological
    /// order, newest commit first), `topo` (keeps a branch's commits contiguous
    /// for clean graph lanes), or `author_date` (reverse-chronological by the
    /// author timestamp instead of the commit timestamp).
    log_order: model.LogOrder = .date,
    /// How many rows the bottom hint bar may wrap onto when its hints overflow
    /// the width: a number (`1` default keeps the classic single truncated line),
    /// `0` to disable wrapping, or `full` for as many rows as the hints need.
    footer_hint_rows: model.FooterHintWrap = .{ .rows = 1 },
    skip_confirm: ConfirmSkips = .{},
    keymap: KeyMap = .{},
    theme: Theme = .{},
    editor: EditorConfig = .{},
    custom_commands: [max_custom_commands]CustomCommand = undefined,
    custom_count: usize = 0,
    /// Not settings: where `load` looked for the repository's own config file
    /// (empty when it had no git directory to look in), and whether the working
    /// tree still has a `.ziggity.ini` from before that file moved into the git
    /// directory. The app uses both to tell the user, once, where to move it.
    repo_config_path: FixedStr(1024) = .{},
    legacy_repo_config: bool = false,

    /// AI features are available only when a generation command is configured.
    pub fn aiConfigured(self: *const Config) bool {
        return self.ai_command.get().len > 0;
    }

    /// Load the configuration: the defaults, then the file in `ZIGGITY_CONFIG`,
    /// then the repository's own `ziggity.ini`, each overriding the previous.
    ///
    /// The repository's file lives in its git directory (`<repo>/.git/ziggity.ini`)
    /// and is never read from the working tree. Several settings are shell lines
    /// (`command.<key>`, `ai.command`, `editor_command`), and a file in the
    /// working tree arrives with any clone or checked-out branch, so reading it
    /// there would let a repository's author pick the commands run by whoever
    /// opens it. Nothing git transfers can place a file in the git directory,
    /// which makes this file as much the user's own as the repository's `config`
    /// and hooks. `git_dir` is the worktree's git directory (empty skips the
    /// repository file); `repo_root` is only used to notice a leftover
    /// `.ziggity.ini` from before the move.
    pub fn load(
        allocator: std.mem.Allocator,
        io: std.Io,
        env_map: *std.process.Environ.Map,
        repo_root: []const u8,
        git_dir: []const u8,
    ) !Config {
        var cfg: Config = .{};

        const global_path = env_map.get("ZIGGITY_CONFIG");
        if (global_path) |path| {
            try cfg.applyFile(allocator, io, path);
        }

        if (git_dir.len > 0) {
            const repo_config = try repoConfigPath(allocator, io, git_dir);
            defer allocator.free(repo_config);
            cfg.repo_config_path.set(repo_config);
            try cfg.applyFile(allocator, io, repo_config);
        }

        // The old location is only looked for, never read, so the app can say
        // where the settings in it went instead of dropping them without a word.
        const legacy = try std.fs.path.join(allocator, &.{ repo_root, legacy_repo_config_name });
        defer allocator.free(legacy);
        const is_global = if (global_path) |path| std.mem.eql(u8, path, legacy) else false;
        if (!is_global) {
            if (std.Io.Dir.statFile(.cwd(), io, legacy, .{})) |_| {
                cfg.legacy_repo_config = true;
            } else |_| {}
        }

        return cfg;
    }

    /// Where the repository whose worktree has git directory `git_dir` keeps its
    /// own config file, whether or not the file exists. Two worktrees of one
    /// repository give the same path, so comparing paths tells whether a switch
    /// crosses into a different repository's configuration. Empty for an empty
    /// `git_dir`. Owned by the caller.
    pub fn repoConfigPath(allocator: std.mem.Allocator, io: std.Io, git_dir: []const u8) ![]u8 {
        if (git_dir.len == 0) return allocator.dupe(u8, "");
        const dir = try repoConfigDir(allocator, io, git_dir);
        defer allocator.free(dir);
        return std.fs.path.join(allocator, &.{ dir, repo_config_name });
    }

    /// The directory that holds a repository's `ziggity.ini`: its git *common*
    /// directory, so every worktree of the repository shares one file. `git_dir`
    /// is the current worktree's git directory; for a linked worktree it holds a
    /// `commondir` file pointing at the common one (gitrepository-layout(5)).
    /// Owned by the caller.
    fn repoConfigDir(allocator: std.mem.Allocator, io: std.Io, git_dir: []const u8) ![]u8 {
        const pointer = try std.fs.path.join(allocator, &.{ git_dir, "commondir" });
        defer allocator.free(pointer);
        const raw = std.Io.Dir.readFileAlloc(.cwd(), io, pointer, allocator, .limited(4096)) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return allocator.dupe(u8, git_dir), // no pointer: this is the common directory
        };
        defer allocator.free(raw);
        const target = std.mem.trim(u8, raw, " \t\r\n");
        if (target.len == 0) return allocator.dupe(u8, git_dir);
        if (std.fs.path.isAbsolute(target)) return allocator.dupe(u8, target);
        return std.fs.path.resolveAlloc(allocator, &.{ git_dir, target });
    }

    fn applyFile(self: *Config, allocator: std.mem.Allocator, io: std.Io, path: []const u8) !void {
        const bytes = std.Io.Dir.readFileAlloc(.cwd(), io, path, allocator, .limited(64 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => |e| return e,
        };
        defer allocator.free(bytes);
        // Relative path values (the AI instruction files) resolve against the
        // directory of this config file.
        const base_dir = std.fs.path.dirname(path) orelse ".";
        self.applyBytesIn(bytes, base_dir);
    }

    /// Apply config text whose relative path values resolve against the current
    /// working directory (no owning config file). Used by tests and callers that
    /// have raw bytes rather than a file.
    pub fn applyBytes(self: *Config, bytes: []const u8) void {
        self.applyBytesIn(bytes, "");
    }

    /// Apply config text; relative path values (the AI instruction files) resolve
    /// against `base_dir` (the directory of the config file they came from), or
    /// are kept as-is when `base_dir` is empty.
    fn applyBytesIn(self: *Config, bytes: []const u8, base_dir: []const u8) void {
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |raw_line| {
            const no_cr = std.mem.trim(u8, raw_line, "\r");
            const without_comment = if (std.mem.indexOfScalar(u8, no_cr, '#')) |idx| no_cr[0..idx] else no_cr;
            const line = std.mem.trim(u8, without_comment, " \t");
            if (line.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = std.mem.trim(u8, line[0..eq], " \t");
            const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
            self.applyEntry(key, value, base_dir);
        }
    }

    /// Resolve a config path `value` against `base_dir` (the directory of the
    /// config file that declared it). An empty or absolute value is returned
    /// unchanged; a relative value (with any leading `./` trimmed) becomes
    /// `<base_dir>/<value>`. Writes into `buf`; returns the original value when
    /// `base_dir` is empty or the result does not fit.
    fn resolveConfigPath(base_dir: []const u8, value: []const u8, buf: []u8) []const u8 {
        if (value.len == 0 or base_dir.len == 0 or std.fs.path.isAbsolute(value)) return value;
        var v = value;
        if (std.mem.startsWith(u8, v, "./")) v = v[2..];
        const bd = std.mem.trimEnd(u8, base_dir, "/");
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ bd, v }) catch value;
    }

    fn applyEntry(self: *Config, key: []const u8, value: []const u8, base_dir: []const u8) void {
        if (std.mem.eql(u8, key, "side_panel_width_percent")) {
            const parsed = std.fmt.parseInt(u8, value, 10) catch return;
            self.side_panel_width_percent = @min(70, @max(20, parsed));
            return;
        }
        if (std.mem.eql(u8, key, "portrait_mode")) {
            if (std.meta.stringToEnum(model.PortraitMode, value)) |v| self.portrait_mode = v;
            return;
        }
        if (std.mem.eql(u8, key, "diff_context")) {
            self.diff_context = std.fmt.parseInt(u8, value, 10) catch self.diff_context;
            return;
        }
        if (std.mem.eql(u8, key, "commit_summary_limit")) {
            self.commit_summary_limit = std.fmt.parseInt(u16, value, 10) catch self.commit_summary_limit;
            return;
        }
        if (std.mem.eql(u8, key, "commit_body_guide")) {
            self.commit_body_guide = std.fmt.parseInt(u16, value, 10) catch self.commit_body_guide;
            return;
        }
        if (std.mem.eql(u8, key, "refresh_interval_secs")) {
            self.refresh_interval_secs = std.fmt.parseInt(u16, value, 10) catch self.refresh_interval_secs;
            return;
        }
        if (std.mem.eql(u8, key, "fetch_interval_secs")) {
            self.fetch_interval_secs = std.fmt.parseInt(u16, value, 10) catch self.fetch_interval_secs;
            return;
        }
        if (std.mem.eql(u8, key, "external_change_interval_secs")) {
            self.external_change_interval_secs = std.fmt.parseInt(u16, value, 10) catch self.external_change_interval_secs;
            return;
        }
        if (std.mem.eql(u8, key, "update_check")) {
            if (parseBool(value)) |on| self.update_check = on;
            return;
        }
        if (std.mem.eql(u8, key, "highlight_conventional_commits")) {
            if (parseBool(value)) |on| self.highlight_conventional_commits = on;
            return;
        }
        if (std.mem.eql(u8, key, "highlight_word_diff")) {
            if (parseBool(value)) |on| self.highlight_word_diff = on;
            return;
        }
        if (std.mem.eql(u8, key, "wrap_diff")) {
            if (parseBool(value)) |on| self.wrap_diff = on;
            return;
        }
        if (std.mem.eql(u8, key, "switch_tabs_with_panel_keys")) {
            if (parseBool(value)) |on| self.switch_tabs_with_panel_keys = on;
            return;
        }
        if (std.mem.eql(u8, key, "ai_command")) {
            self.ai_command.set(value);
            return;
        }
        if (std.mem.eql(u8, key, "auto_generate_commit_title")) {
            if (parseBool(value)) |on| self.auto_generate_commit_title = on;
            return;
        }
        if (std.mem.eql(u8, key, "auto_generate_commit_description")) {
            if (parseBool(value)) |on| self.auto_generate_commit_description = on;
            return;
        }
        if (std.mem.eql(u8, key, "ai_commit_style_defaults")) {
            if (parseBool(value)) |on| self.ai_commit_style_defaults = on;
            return;
        }
        if (std.mem.eql(u8, key, "prepare_commit_msg_hook")) {
            if (parseBool(value)) |on| self.prepare_commit_msg_hook = on;
            return;
        }
        if (std.mem.eql(u8, key, "reword_on_amend")) {
            if (parseBool(value)) |on| self.reword_on_amend = on;
            return;
        }
        if (std.mem.eql(u8, key, "expand_focused_side_panel")) {
            if (parseBool(value)) |on| self.expand_focused_side_panel = on;
            return;
        }
        if (std.mem.eql(u8, key, "collapse_status")) {
            if (parseBool(value)) |on| self.collapse_status = on;
            return;
        }
        if (std.mem.eql(u8, key, "show_file_tree")) {
            if (parseBool(value)) |on| self.show_file_tree = on;
            return;
        }
        if (std.mem.eql(u8, key, "pr_status")) {
            if (parseBool(value)) |on| self.pr_status = on;
            return;
        }
        if (std.mem.eql(u8, key, "staging_split")) {
            if (std.ascii.eqlIgnoreCase(value, "auto")) {
                self.staging_split = .auto;
            } else if (std.ascii.eqlIgnoreCase(value, "on")) {
                self.staging_split = .on;
            } else if (std.ascii.eqlIgnoreCase(value, "off")) {
                self.staging_split = .off;
            }
            return;
        }
        if (std.mem.eql(u8, key, "expanded_side_panel_weight")) {
            self.expanded_side_panel_weight = @max(1, std.fmt.parseInt(u8, value, 10) catch self.expanded_side_panel_weight);
            return;
        }
        if (std.mem.eql(u8, key, "result_dialog")) {
            if (std.meta.stringToEnum(ResultDialog, value)) |v| self.result_dialog = v;
            return;
        }
        if (std.mem.eql(u8, key, "command_output")) {
            if (std.meta.stringToEnum(CommandOutput, value)) |v| self.command_output = v;
            return;
        }
        if (std.mem.eql(u8, key, "branch_sort_order")) {
            if (std.meta.stringToEnum(model.BranchSortOrder, value)) |v| self.branch_sort_order = v;
            return;
        }
        if (std.mem.eql(u8, key, "commit_graph")) {
            if (std.meta.stringToEnum(model.CommitGraphMode, value)) |v| self.commit_graph = v;
            return;
        }
        if (std.mem.eql(u8, key, "commit_graph_scope")) {
            if (std.meta.stringToEnum(model.CommitGraphScope, value)) |v| self.commit_graph_scope = v;
            return;
        }
        if (std.mem.eql(u8, key, "fetch_prune_mode")) {
            if (std.meta.stringToEnum(model.FetchPruneMode, value)) |v| self.fetch_prune_mode = v;
            return;
        }
        if (std.mem.eql(u8, key, "pull_mode")) {
            if (std.meta.stringToEnum(model.PullMode, value)) |v| self.pull_mode = v;
            return;
        }
        if (std.mem.eql(u8, key, "filter_mode")) {
            if (std.meta.stringToEnum(textmatch.FilterMode, value)) |v| self.filter_mode = v;
            return;
        }
        if (std.mem.eql(u8, key, "log_order")) {
            if (std.meta.stringToEnum(model.LogOrder, value)) |v| self.log_order = v;
            return;
        }
        if (std.mem.eql(u8, key, "footer_hint_rows")) {
            if (std.mem.eql(u8, value, "full")) {
                self.footer_hint_rows = .full;
            } else if (std.fmt.parseInt(u16, value, 10)) |n| {
                self.footer_hint_rows = if (n == 0) .off else .{ .rows = n };
            } else |_| {}
            return;
        }
        if (std.mem.eql(u8, key, "file_sort_order")) {
            if (std.meta.stringToEnum(model.FileSortOrder, value)) |v| self.file_sort_order = v;
            return;
        }
        if (std.mem.eql(u8, key, "editor_preset")) {
            self.editor.preset.set(value);
            return;
        }
        if (std.mem.eql(u8, key, "editor_command")) {
            self.editor.command.set(value);
            return;
        }
        if (std.mem.eql(u8, key, "editor_in_terminal")) {
            if (parseBool(value)) |on| self.editor.in_terminal = on;
            return;
        }
        // The `ai.*` family groups every AI setting under one visible namespace.
        // The older flat keys (ai_command, auto_generate_commit_title/description,
        // ai_commit_style_defaults) are still accepted as aliases, handled above.
        if (std.mem.startsWith(u8, key, "ai.")) {
            const sub = key["ai.".len..];
            if (std.mem.eql(u8, sub, "command")) {
                self.ai_command.set(value);
            } else if (std.mem.eql(u8, sub, "commit.auto_title")) {
                if (parseBool(value)) |on| self.auto_generate_commit_title = on;
            } else if (std.mem.eql(u8, sub, "commit.auto_description")) {
                if (parseBool(value)) |on| self.auto_generate_commit_description = on;
            } else if (std.mem.eql(u8, sub, "commit.style_defaults")) {
                if (parseBool(value)) |on| self.ai_commit_style_defaults = on;
            } else if (std.mem.eql(u8, sub, "commit.instructions")) {
                var buf: [1024]u8 = undefined;
                self.ai_commit_instructions.set(resolveConfigPath(base_dir, value, &buf));
            } else if (std.mem.eql(u8, sub, "pr.instructions")) {
                var buf: [1024]u8 = undefined;
                self.ai_pr_instructions.set(resolveConfigPath(base_dir, value, &buf));
            }
            return; // an unknown ai.* key is ignored, like any other
        }
        if (std.mem.startsWith(u8, key, "skip_confirm.")) {
            const name = key["skip_confirm.".len..];
            const on = parseBool(value) orelse return;
            inline for (@typeInfo(ConfirmSkips).@"struct".field_names) |fname| {
                if (std.mem.eql(u8, name, fname)) {
                    @field(self.skip_confirm, fname) = on;
                    return;
                }
            }
            return;
        }

        if (std.mem.startsWith(u8, key, "command.")) {
            if (self.custom_count >= max_custom_commands) return;
            if (value.len == 0 or value.len > 256) return;
            const binding = parseBinding(key["command.".len..]) orelse return;
            var cc = CustomCommand{ .binding = binding, .len = value.len };
            @memcpy(cc.buf[0..value.len], value);
            self.custom_commands[self.custom_count] = cc;
            self.custom_count += 1;
            return;
        }

        if (std.mem.startsWith(u8, key, "color.")) {
            const color_name = key["color.".len..];
            const parsed = std.fmt.parseInt(u8, value, 10) catch return;
            inline for (@typeInfo(Theme).@"struct".field_names) |fname| {
                if (std.mem.eql(u8, color_name, fname)) {
                    @field(self.theme, fname) = parsed;
                    return;
                }
            }
            return;
        }

        const key_name = if (std.mem.startsWith(u8, key, "key.")) key["key.".len..] else return;
        const binding = parseBinding(value) orelse return;
        inline for (@typeInfo(KeyMap).@"struct".field_names) |fname| {
            if (std.mem.eql(u8, key_name, fname)) {
                @field(self.keymap, fname) = binding;
                return;
            }
        }
    }
};

pub fn parseBool(value: []const u8) ?bool {
    if (std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "yes") or std.mem.eql(u8, value, "on")) return true;
    if (std.mem.eql(u8, value, "false") or std.mem.eql(u8, value, "0") or std.mem.eql(u8, value, "no") or std.mem.eql(u8, value, "off")) return false;
    return null;
}

pub fn parseBinding(raw: []const u8) ?Binding {
    const value = std.mem.trim(u8, raw, " \t");
    if (value.len == 0) return null;
    if (std.mem.startsWith(u8, value, "ctrl+")) {
        const rest = value["ctrl+".len..];
        if (rest.len != 1) return null;
        return .{ .codepoint = rest[0], .ctrl = true };
    }
    if (std.mem.startsWith(u8, value, "alt+")) {
        const rest = value["alt+".len..];
        if (rest.len != 1) return null;
        return .{ .codepoint = rest[0], .alt = true };
    }
    if (std.mem.eql(u8, value, "space")) return .{ .codepoint = ' ' };
    if (std.mem.eql(u8, value, "enter")) return .{ .codepoint = 0x0d };
    if (std.mem.eql(u8, value, "tab")) return .{ .codepoint = 0x09 };
    if (std.mem.eql(u8, value, "esc")) return .{ .codepoint = 0x1b };
    if (std.mem.eql(u8, value, "backspace")) return .{ .codepoint = 0x7f };
    if (value.len == 1) return .{ .codepoint = value[0] };
    return null;
}

test "config parser applies key overrides and bounded layout" {
    var cfg: Config = .{};
    cfg.applyBytes(
        \\side_panel_width_percent = 80
        \\key.quit = x
        \\key.push = ctrl+p
    );
    try std.testing.expectEqual(@as(u8, 70), cfg.side_panel_width_percent);
    try std.testing.expectEqual(@as(u21, 'x'), cfg.keymap.quit.codepoint);
    try std.testing.expectEqual(@as(u21, 'p'), cfg.keymap.push.codepoint);
    try std.testing.expect(cfg.keymap.push.ctrl);
}

test "Binding.label renders the key with its modifiers" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("r", (Binding{ .codepoint = 'r' }).label(&buf));
    try std.testing.expectEqualStrings("ctrl+r", (Binding{ .codepoint = 'r', .ctrl = true }).label(&buf));
    try std.testing.expectEqualStrings("shift+T", (Binding{ .codepoint = 'T', .shift = true }).label(&buf));
    try std.testing.expectEqualStrings("@", (Binding{ .codepoint = '@' }).label(&buf));
    // A remapped reword key is reflected, which is the point of using label().
    try std.testing.expectEqualStrings("ctrl+w", (Binding{ .codepoint = 'w', .ctrl = true }).label(&buf));
}

test "reword_on_amend defaults off and parses" {
    const def: Config = .{};
    try std.testing.expect(!def.reword_on_amend);
    var cfg: Config = .{};
    cfg.applyBytes("reword_on_amend = true");
    try std.testing.expect(cfg.reword_on_amend);
}

test "fetch_interval_secs defaults to 60 and parses (0 disables)" {
    const def: Config = .{};
    try std.testing.expectEqual(@as(u16, 60), def.fetch_interval_secs);

    var cfg: Config = .{};
    cfg.applyBytes("fetch_interval_secs = 120");
    try std.testing.expectEqual(@as(u16, 120), cfg.fetch_interval_secs);

    var off: Config = .{};
    off.applyBytes("fetch_interval_secs = 0");
    try std.testing.expectEqual(@as(u16, 0), off.fetch_interval_secs);
}

test "update_check defaults to on and parses" {
    var cfg: Config = .{};
    try std.testing.expect(cfg.update_check);
    cfg.applyBytes("update_check = false");
    try std.testing.expect(!cfg.update_check);
    cfg.applyBytes("update_check = true");
    try std.testing.expect(cfg.update_check);
}

test "commit_summary_limit parses and defaults to 50" {
    const def: Config = .{};
    try std.testing.expectEqual(@as(u16, 50), def.commit_summary_limit);

    var cfg: Config = .{};
    cfg.applyBytes("commit_summary_limit = 72");
    try std.testing.expectEqual(@as(u16, 72), cfg.commit_summary_limit);

    var off: Config = .{};
    off.applyBytes("commit_summary_limit = 0");
    try std.testing.expectEqual(@as(u16, 0), off.commit_summary_limit);
}

test "ai.* namespace sets the AI settings, with the old flat keys as aliases" {
    // Instruction paths are empty by default (the loader fills in the .ziggity/
    // defaults), and the style defaults are on.
    const def: Config = .{};
    try std.testing.expectEqual(@as(usize, 0), def.ai_commit_instructions.get().len);
    try std.testing.expectEqual(@as(usize, 0), def.ai_pr_instructions.get().len);
    try std.testing.expect(def.ai_commit_style_defaults);

    var cfg: Config = .{};
    cfg.applyBytes(
        \\ai.command = llm -m gpt
        \\ai.commit.auto_title = true
        \\ai.commit.auto_description = yes
        \\ai.commit.style_defaults = false
        \\ai.commit.instructions = docs/commit.md
        \\ai.pr.instructions = /abs/pr.md
    );
    try std.testing.expectEqualStrings("llm -m gpt", cfg.ai_command.get());
    try std.testing.expect(cfg.auto_generate_commit_title);
    try std.testing.expect(cfg.auto_generate_commit_description);
    try std.testing.expect(!cfg.ai_commit_style_defaults);
    // No owning config file (applyBytes): relative paths are kept as-is.
    try std.testing.expectEqualStrings("docs/commit.md", cfg.ai_commit_instructions.get());
    try std.testing.expectEqualStrings("/abs/pr.md", cfg.ai_pr_instructions.get());

    // With an owning config-file directory, a relative instruction path resolves
    // against it (and `./` is trimmed); an absolute one is kept.
    var rel: Config = .{};
    rel.applyBytesIn(
        \\ai.commit.instructions = ./commit-instructions.md
        \\ai.pr.instructions = /etc/pr.md
    , "/home/me/.config/ziggity");
    try std.testing.expectEqualStrings("/home/me/.config/ziggity/commit-instructions.md", rel.ai_commit_instructions.get());
    try std.testing.expectEqualStrings("/etc/pr.md", rel.ai_pr_instructions.get());

    // The pre-namespace flat keys still work (back-compat aliases).
    var old: Config = .{};
    old.applyBytes(
        \\ai_command = pi -p
        \\auto_generate_commit_title = true
        \\ai_commit_style_defaults = false
    );
    try std.testing.expectEqualStrings("pi -p", old.ai_command.get());
    try std.testing.expect(old.auto_generate_commit_title);
    try std.testing.expect(!old.ai_commit_style_defaults);

    // An unknown ai.* key is ignored, like any other unknown key.
    var unk: Config = .{};
    unk.applyBytes("ai.bogus = whatever");
    try std.testing.expectEqual(@as(usize, 0), unk.ai_command.get().len);
}

test "resolveConfigPath resolves relative values against the config-file dir" {
    var buf: [1024]u8 = undefined;
    // Relative resolves against base_dir; a trailing slash on base_dir is fine.
    try std.testing.expectEqualStrings("/cfg/x.md", Config.resolveConfigPath("/cfg", "x.md", &buf));
    try std.testing.expectEqualStrings("/cfg/x.md", Config.resolveConfigPath("/cfg/", "./x.md", &buf));
    // Absolute values are kept as-is.
    try std.testing.expectEqualStrings("/abs/x.md", Config.resolveConfigPath("/cfg", "/abs/x.md", &buf));
    // Empty value or empty base_dir: unchanged.
    try std.testing.expectEqualStrings("", Config.resolveConfigPath("/cfg", "", &buf));
    try std.testing.expectEqualStrings("x.md", Config.resolveConfigPath("", "x.md", &buf));
}

test "commit_body_guide parses and defaults to 72" {
    const def: Config = .{};
    try std.testing.expectEqual(@as(u16, 72), def.commit_body_guide);

    var cfg: Config = .{};
    cfg.applyBytes("commit_body_guide = 80");
    try std.testing.expectEqual(@as(u16, 80), cfg.commit_body_guide);

    var off: Config = .{};
    off.applyBytes("commit_body_guide = 0");
    try std.testing.expectEqual(@as(u16, 0), off.commit_body_guide);
}

test "prepare_commit_msg_hook parses and defaults on" {
    const def: Config = .{};
    try std.testing.expect(def.prepare_commit_msg_hook);

    var cfg: Config = .{};
    cfg.applyBytes("prepare_commit_msg_hook = false");
    try std.testing.expect(!cfg.prepare_commit_msg_hook);
}

test "config parser applies theme colors and newer keybindings" {
    var cfg: Config = .{};
    cfg.applyBytes(
        \\color.selected_bg = 5
        \\color.added = 2
        \\key.fast_forward = F
        \\key.command_log = L
    );
    try std.testing.expectEqual(@as(u8, 5), cfg.theme.selected_bg);
    try std.testing.expectEqual(@as(u8, 2), cfg.theme.added);
    try std.testing.expectEqual(@as(u8, 11), cfg.theme.warning); // default preserved
    try std.testing.expectEqual(@as(u21, 'F'), cfg.keymap.fast_forward.codepoint);
    try std.testing.expectEqual(@as(u21, 'L'), cfg.keymap.command_log.codepoint);
}

test "config parser applies result-dialog, command-output, and skip-confirm flags" {
    var cfg: Config = .{};
    // Defaults: dialog only on error, custom output shown,
    // confirmations on.
    try std.testing.expectEqual(ResultDialog.on_error, cfg.result_dialog);
    try std.testing.expectEqual(CommandOutput.show, cfg.command_output);
    try std.testing.expectEqual(model.BranchSortOrder.date, cfg.branch_sort_order);
    try std.testing.expectEqual(StagingSplitMode.auto, cfg.staging_split); // auto by default
    try std.testing.expect(!cfg.skip_confirm.discard_all);
    try std.testing.expect(!cfg.skip_confirm.amend); // amend confirms by default
    // The opt-in prompts default to off (skip), so behavior is unchanged.
    try std.testing.expect(cfg.skip_confirm.discard_selection);
    try std.testing.expect(cfg.skip_confirm.drop_stash);
    try std.testing.expect(cfg.skip_confirm.reset_hard);
    try std.testing.expectEqual(model.CommitGraphMode.on, cfg.commit_graph); // graph on by default
    try std.testing.expectEqual(model.CommitGraphScope.current, cfg.commit_graph_scope); // current branch by default
    try std.testing.expectEqual(model.PullMode.git, cfg.pull_mode); // honor git pull.rebase by default
    try std.testing.expectEqual(model.PortraitMode.auto, cfg.portrait_mode); // auto orientation by default
    try std.testing.expectEqual(textmatch.FilterMode.substring, cfg.filter_mode); // substring by default
    try std.testing.expectEqual(model.LogOrder.date, cfg.log_order); // date order by default
    try std.testing.expect(!cfg.aiConfigured()); // no ai_command -> AI unavailable
    try std.testing.expect(!cfg.auto_generate_commit_title);
    try std.testing.expect(!cfg.auto_generate_commit_description);
    try std.testing.expect(cfg.ai_commit_style_defaults); // built-in style guidance on by default

    cfg.applyBytes(
        \\result_dialog = always
        \\command_output = silent
        \\ai_command = pi -p
        \\auto_generate_commit_title = true
        \\auto_generate_commit_description = yes
        \\ai_commit_style_defaults = false
        \\skip_confirm.discard_all = true
        \\skip_confirm.amend = true
        \\skip_confirm.undo = yes
        \\skip_confirm.drop_stash = false
        \\skip_confirm.bogus = true
        \\result_dialog = nonsense
        \\branch_sort_order = recency
        \\file_sort_order = status
        \\commit_graph = focused
        \\commit_graph_scope = all
        \\fetch_prune_mode = on
        \\pull_mode = menu
        \\filter_mode = fuzzy
        \\portrait_mode = always
        \\log_order = topo
        \\expand_focused_side_panel = true
        \\expanded_side_panel_weight = 3
        \\staging_split = on
        \\show_file_tree = true
        \\pr_status = false
    );
    try std.testing.expectEqual(model.CommitGraphMode.focused, cfg.commit_graph);
    try std.testing.expectEqual(model.CommitGraphScope.all, cfg.commit_graph_scope);
    try std.testing.expectEqual(model.FetchPruneMode.on, cfg.fetch_prune_mode); // default git, overridden
    try std.testing.expectEqual(model.PullMode.menu, cfg.pull_mode);
    try std.testing.expectEqual(textmatch.FilterMode.fuzzy, cfg.filter_mode); // default substring, overridden
    try std.testing.expectEqual(model.PortraitMode.always, cfg.portrait_mode); // default auto, overridden
    try std.testing.expectEqual(model.LogOrder.topo, cfg.log_order);
    try std.testing.expect(cfg.aiConfigured());
    try std.testing.expectEqualStrings("pi -p", cfg.ai_command.get());
    try std.testing.expect(cfg.auto_generate_commit_title);
    try std.testing.expect(cfg.auto_generate_commit_description);
    try std.testing.expect(!cfg.ai_commit_style_defaults); // default true, overridden to false
    try std.testing.expectEqual(StagingSplitMode.on, cfg.staging_split);
    try std.testing.expectEqual(ResultDialog.always, cfg.result_dialog); // valid set; bad value ignored
    try std.testing.expectEqual(CommandOutput.silent, cfg.command_output);
    try std.testing.expectEqual(model.BranchSortOrder.recency, cfg.branch_sort_order);
    try std.testing.expectEqual(model.FileSortOrder.status, cfg.file_sort_order); // default name, overridden
    cfg.applyBytes("staging_split = auto");
    try std.testing.expectEqual(StagingSplitMode.auto, cfg.staging_split);
    try std.testing.expect(cfg.skip_confirm.discard_all);
    try std.testing.expect(cfg.skip_confirm.amend);
    try std.testing.expect(cfg.skip_confirm.undo);
    try std.testing.expect(!cfg.skip_confirm.drop_stash); // opted in to the prompt
    try std.testing.expect(cfg.skip_confirm.reset_hard); // untouched: still no prompt
    try std.testing.expect(!cfg.skip_confirm.merge_branch); // untouched
    try std.testing.expect(cfg.expand_focused_side_panel);
    try std.testing.expectEqual(@as(u8, 3), cfg.expanded_side_panel_weight);
    try std.testing.expect(cfg.show_file_tree);
    try std.testing.expect(!cfg.pr_status); // default true, overridden to false
}

test "fetch_prune_mode defaults to git and parses on, off, and bad values" {
    var cfg: Config = .{};
    try std.testing.expectEqual(model.FetchPruneMode.git, cfg.fetch_prune_mode); // default
    cfg.applyBytes("fetch_prune_mode = off");
    try std.testing.expectEqual(model.FetchPruneMode.off, cfg.fetch_prune_mode);
    cfg.applyBytes("fetch_prune_mode = on");
    try std.testing.expectEqual(model.FetchPruneMode.on, cfg.fetch_prune_mode);
    cfg.applyBytes("fetch_prune_mode = nonsense"); // unknown: left unchanged
    try std.testing.expectEqual(model.FetchPruneMode.on, cfg.fetch_prune_mode);
}

test "footer_hint_rows defaults to 1 and parses a number, 0, or full" {
    var cfg: Config = .{};
    try std.testing.expectEqual(@as(u16, 1), cfg.footer_hint_rows.rows); // default: single line
    try std.testing.expectEqual(@as(u16, 1), cfg.footer_hint_rows.cap());

    cfg.applyBytes("footer_hint_rows = 4");
    try std.testing.expectEqual(@as(u16, 4), cfg.footer_hint_rows.cap());

    cfg.applyBytes("footer_hint_rows = 0"); // disabled -> single line (cap 1)
    try std.testing.expectEqual(model.FooterHintWrap.off, cfg.footer_hint_rows);
    try std.testing.expectEqual(@as(u16, 1), cfg.footer_hint_rows.cap());

    cfg.applyBytes("footer_hint_rows = full");
    try std.testing.expectEqual(model.FooterHintWrap.full, cfg.footer_hint_rows);

    cfg.applyBytes("footer_hint_rows = nonsense"); // bad value: unchanged
    try std.testing.expectEqual(model.FooterHintWrap.full, cfg.footer_hint_rows);
}

test "every on/off, choice and number setting is read from the config file under its own name" {
    // A setting declared on `Config` with no branch in `applyEntry` is dropped
    // without a word, so this walks the fields instead of listing them. The
    // grouped settings (`key.*`, `color.*`, `skip_confirm.*`, `ai.*`, the editor)
    // have their own tests.
    // Fields the loader fills in on its own; no config key sets them.
    const internal = [_][]const u8{ "legacy_repo_config", "custom_count" };
    const info = @typeInfo(Config).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        const is_internal = comptime for (internal) |n| {
            if (std.mem.eql(u8, n, name)) break true;
        } else false;
        if (is_internal) continue;

        const defaults: Config = .{};
        var cfg: Config = .{};
        var buf: [128]u8 = undefined;
        errdefer std.debug.print("config key not read: {s}\n", .{name});
        switch (@typeInfo(T)) {
            .bool => {
                const want = !@field(defaults, name);
                cfg.applyBytes(try std.fmt.bufPrint(&buf, "{s} = {}", .{ name, want }));
                try std.testing.expectEqual(want, @field(cfg, name));
            },
            .@"enum" => {
                const other: ?T = comptime for (std.enums.values(T)) |v| {
                    if (v != @field(Config{}, name)) break v;
                } else null;
                if (other) |want| {
                    cfg.applyBytes(try std.fmt.bufPrint(&buf, "{s} = {s}", .{ name, @tagName(want) }));
                    try std.testing.expectEqual(want, @field(cfg, name));
                }
            },
            .int => {
                const want = @field(defaults, name) + 1;
                cfg.applyBytes(try std.fmt.bufPrint(&buf, "{s} = {d}", .{ name, want }));
                try std.testing.expectEqual(want, @field(cfg, name));
            },
            else => {},
        }
    }
}

test "config parser stores custom commands bound to keys" {
    var cfg: Config = .{};
    cfg.applyBytes(
        \\command.C = git commit --amend --no-edit
        \\command.ctrl+t = ctags -R .
    );
    try std.testing.expectEqual(@as(usize, 2), cfg.custom_count);
    try std.testing.expectEqual(@as(u21, 'C'), cfg.custom_commands[0].binding.codepoint);
    try std.testing.expectEqualStrings("git commit --amend --no-edit", cfg.custom_commands[0].command());
    try std.testing.expect(cfg.custom_commands[1].binding.ctrl);
    try std.testing.expectEqualStrings("ctags -R .", cfg.custom_commands[1].command());
}
