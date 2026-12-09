//! The hunk/line staging view: opening a file into it, loading the per-side
//! diff, moving the line cursor, the single/split layout toggle, and applying a
//! line/hunk/range selection to the index via `git apply`. Free functions over
//! `*App`; the staging state (`staging`, `staging_diff`, cursor, …) lives on App.
const std = @import("std");

const app_mod = @import("app.zig");
const config_mod = @import("config.zig");
const diff_mod = @import("diff.zig");
const model = @import("model.zig");
const patch_mod = @import("patch.zig");

const App = app_mod.App;

pub fn openStaging(app: *App) !void {
    const file = app.selectedFile() orelse {
        try app.setMessage("no file selected", .{});
        return;
    };
    // An untracked file has nothing in the index yet: its staging view shows the
    // whole content as additions (see `sideDiff`), and a first partial stage
    // writes the picked lines as its index content.
    const untracked = !file.tracked and !file.has_staged;
    if (untracked and std.mem.endsWith(u8, file.path, "/"))
        return app.setMessage("open a file inside {s} to stage it line by line", .{file.path});
    const path = try app.allocator.dupe(u8, file.path);
    clearStaging(app);
    app.staging_path = path;
    app.staging_untracked = untracked;
    app.staging_staged_view = false;
    app.main_origin = .files;
    app.focus = .main;
    app.staging_active = true;
    // The layout is fully decided by the config each time a file opens; `\`
    // overrides it for the current file only (not remembered across files).
    app.staging_split = stagingLayoutForOpen(app.config.staging_split, file.has_staged and file.has_unstaged);
    try loadStaging(app, false);
    if (untracked and (app.staging == null or app.staging.?.hunks.len == 0)) {
        // Empty, binary, or too large to diff: there are no lines to pick.
        try closeStaging(app);
        return app.setMessage("no lines to pick in {s}; stage it whole with space", .{file.path});
    }
    try app.setMessage("staging {s}", .{file.path});
}

/// One side of the open file's diff. An untracked file has no index entry to
/// diff against, so its unstaged side is its whole content as additions and its
/// staged side is empty.
fn sideDiff(app: *App, staged: bool) ![]u8 {
    if (app.staging_untracked) {
        if (staged) return app.allocator.alloc(u8, 0);
        return app.git.untrackedFileDiff(app.staging_path, app.config.diff_context);
    }
    return app.git.rawFileDiff(app.staging_path, staged, app.config.diff_context, .apply);
}

/// An untracked file stops being one once something puts it in the index (a
/// first stage here, or a `git add` elsewhere); from then on its diffs come from
/// the index like any other file's.
fn syncStagingUntracked(app: *App) void {
    if (!app.staging_untracked) return;
    if (app.git.pathInIndex(app.staging_path)) |in_index| {
        if (in_index) app.staging_untracked = false;
    } else |_| {}
}

/// Reload the staging diff for the current side. `keep_cursor` preserves the
/// cursor position (clamped) instead of resetting to the first change — used
/// after staging/unstaging a line so the cursor stays put and repeated space
/// keeps applying the lines that shift up into it.
pub fn loadStaging(app: *App, keep_cursor: bool) !void {
    return loadStagingSide(app, keep_cursor, true);
}

/// Reload the staging view after a stage/unstage/discard edit. Unlike opening a
/// file, this does NOT auto-flip to the other side when the current side empties:
/// staging a whole side should leave you where you are, not jump you into the
/// other section (where a reflexive `space` would undo what you just staged).
/// Only when the file is fully clean — nothing left on either side — is there
/// nothing to stage, so the view closes back to the Files panel.
pub fn reloadStagingAfterEdit(app: *App) !void {
    try loadStagingSide(app, true, false);
    if (app.staging_diff.len == 0) {
        // Current side is empty; if the other side is empty too the file is
        // fully clean, so leave the staging view instead of sitting on a blank
        // pane. Otherwise stay put (the empty side shows its "no changes" hint).
        const other = sideDiff(app, !app.staging_staged_view) catch return;
        defer app.allocator.free(other);
        if (other.len == 0) {
            // Unstaging every line of a newly added file takes it out of the
            // index, so it is untracked again: stay open on its content (now
            // all unstaged) instead of closing.
            if (!app.staging_untracked and !(app.git.pathInIndex(app.staging_path) catch true)) {
                app.staging_untracked = true;
                app.staging_staged_view = false;
                try loadStagingSide(app, true, false);
                if (app.staging_diff.len > 0) return;
            }
            return closeStaging(app);
        }
    }
}

/// Idle-tick refresh for the open staging view: pick up external edits to the
/// file (an editor save, a script) by reloading the diff, but only when it has
/// actually changed, so the hunk cursor does not jump when nothing happened.
/// Skipped mid patch-edit or during an in-progress range selection, where a
/// reload would pull the ground out from under the user.
pub fn refreshStagingIfChanged(app: *App) !void {
    if (!app.staging_active or app.staging_patch_mode or app.staging_anchor != null) return;
    // An untracked file added elsewhere now diffs against the index.
    const was_untracked = app.staging_untracked;
    syncStagingUntracked(app);
    if (was_untracked != app.staging_untracked) return reloadStagingAfterEdit(app);
    const fresh = sideDiff(app, app.staging_staged_view) catch return;
    defer app.allocator.free(fresh);
    var changed = !std.mem.eql(u8, fresh, app.staging_diff);
    if (!changed and app.staging_split) {
        // In split view the read-only pane can change on its own, so check it too.
        const other = sideDiff(app, !app.staging_staged_view) catch return;
        defer app.allocator.free(other);
        changed = !std.mem.eql(u8, other, app.staging_other_diff);
    }
    if (changed) try reloadStagingAfterEdit(app);
}

/// Reload the staging diff. `allow_flip` auto-switches to the other side when
/// the active one is empty — wanted on open / after staging (so a fully-staged
/// file shows the staged side rather than a blank pane), but NOT when the user
/// deliberately switches with `[`/`]`, where they should be able to land on an
/// empty side and see the "no changes" message.
pub fn loadStagingSide(app: *App, keep_cursor: bool, allow_flip: bool) !void {
    if (app.staging) |*parsed| parsed.deinit(app.allocator);
    app.staging = null;
    app.allocator.free(app.staging_diff);
    app.staging_diff = &.{};

    syncStagingUntracked(app);
    app.staging_diff = sideDiff(app, app.staging_staged_view) catch
        try app.allocator.dupe(u8, "");

    // If the active side has no diff but the other side does, switch to it — e.g.
    // opening a fully-staged file shows the staged changes rather than a blank
    // unstaged pane (and after staging the last change, flip to staged).
    if (allow_flip and app.staging_diff.len == 0) {
        const other = sideDiff(app, !app.staging_staged_view) catch
            try app.allocator.dupe(u8, "");
        if (other.len > 0) {
            app.allocator.free(app.staging_diff);
            app.staging_diff = other;
            app.staging_staged_view = !app.staging_staged_view;
        } else {
            app.allocator.free(other);
        }
    }

    app.staging = try diff_mod.parse(app.allocator, app.staging_diff);

    // In split view, also load the other side's diff for the read-only pane.
    app.allocator.free(app.staging_other_diff);
    app.staging_other_diff = &.{};
    if (app.staging_split) {
        app.staging_other_diff = sideDiff(app, !app.staging_staged_view) catch
            try app.allocator.dupe(u8, "");
    }

    app.staging_anchor = null;
    if (keep_cursor) {
        app.staging_cursor = @min(@max(app.staging_cursor, stagingFirstLine(app)), stagingLastLine(app));
    } else {
        app.staging_cursor = stagingFirstLine(app);
    }
    scrollToStagingCursor(app);
}

pub fn toggleStagingSide(app: *App) !void {
    app.staging_staged_view = !app.staging_staged_view;
    // Don't auto-flip back: an explicit switch may land on an empty side, which
    // then shows the "no changes on this side" message.
    try loadStagingSide(app, false, false);
    try app.setMessage("{s} changes", .{if (app.staging_staged_view) "staged" else "unstaged"});
}

/// The staging layout a file opens with, decided entirely by the config mode
/// and whether the file has both staged and unstaged changes ("mixed"):
/// `off` always single, `on` always split, `auto` splits a mixed file only.
/// `\` overrides the result for the current file (see `toggleStagingSplit`).
pub fn stagingLayoutForOpen(mode: config_mod.StagingSplitMode, mixed: bool) bool {
    return switch (mode) {
        .off => false,
        .on => true,
        .auto => mixed,
    };
}

pub fn toggleStagingSplit(app: *App) !void {
    app.staging_split = !app.staging_split;
    try loadStaging(app, true); // (re)load or drop the other side's diff
    try app.setMessage("{s} staging view", .{if (app.staging_split) "split" else "single"});
}

pub fn toggleStagingRange(app: *App) void {
    app.staging_anchor = if (app.staging_anchor == null) app.staging_cursor else null;
}

/// Line index of the first selectable line (the first hunk's `@@` line).
pub fn stagingFirstLine(app: *const App) usize {
    const parsed = app.staging orelse return 0;
    if (parsed.hunks.len == 0) return 0;
    return parsed.hunks[0].start_line;
}

pub fn stagingLastLine(app: *const App) usize {
    const lines = std.mem.count(u8, app.staging_diff, "\n");
    if (lines == 0) return stagingFirstLine(app);
    return lines - 1;
}

pub fn moveStagingCursor(app: *App, delta: i8) void {
    const first = stagingFirstLine(app);
    const last = stagingLastLine(app);
    if (delta < 0) {
        if (app.staging_cursor > first) app.staging_cursor -= 1;
    } else if (app.staging_cursor < last) {
        app.staging_cursor += 1;
    }
    scrollToStagingCursor(app);
}

/// Jump the cursor to the `@@` header of the previous or next hunk, so you can
/// skip whole hunks instead of stepping line by line. From inside a hunk,
/// "previous" lands on that hunk's own header first, then earlier ones. A no-op
/// past the first/last hunk. Drops any in-progress range (this is navigation).
pub fn moveStagingHunk(app: *App, forward: bool) void {
    const parsed = app.staging orelse return;
    if (parsed.hunks.len == 0) return;
    const cur = stagingHunkAt(app, app.staging_cursor) orelse 0;
    var target: usize = cur;
    if (forward) {
        if (cur + 1 >= parsed.hunks.len) return; // already at the last hunk
        target = cur + 1;
    } else if (app.staging_cursor > parsed.hunks[cur].start_line) {
        target = cur; // from a body line, snap to this hunk's header
    } else {
        if (cur == 0) return; // already at the first hunk's header
        target = cur - 1;
    }
    app.staging_anchor = null;
    app.staging_cursor = parsed.hunks[target].start_line;
    scrollToStagingCursor(app);
}

/// Move the line cursor to a mouse-clicked line. `pane` says which diff pane was
/// clicked (`.main` = the active side, `.other` = the read-only side in a split
/// view) and `line` is the line index within that pane's diff. Clicking the
/// other side switches to it first; the cursor is clamped into the hunk area and
/// any in-progress range selection is dropped.
pub fn clickStagingLine(app: *App, pane: app_mod.SelPane, line: usize) !void {
    if (pane == .other) try toggleStagingSide(app);
    const first = stagingFirstLine(app);
    const last = stagingLastLine(app);
    app.staging_anchor = null; // a plain click starts a fresh single-line selection
    app.staging_cursor = if (line < first) first else if (line > last) last else line;
    scrollToStagingCursor(app);
}

pub fn scrollToStagingCursor(app: *App) void {
    const height: usize = if (app.main_view_height == 0) 20 else app.main_view_height;
    if (app.staging_cursor < app.main_scroll) {
        app.main_scroll = app.staging_cursor;
    } else if (app.staging_cursor >= app.main_scroll + height) {
        app.main_scroll = app.staging_cursor + 1 - height;
    }
}

/// The hunk index whose body or header line contains `abs`, or null.
pub fn stagingHunkAt(app: *const App, abs: usize) ?usize {
    const parsed = app.staging orelse return null;
    for (parsed.hunks, 0..) |hunk, idx| {
        if (abs >= hunk.start_line and abs < hunk.end_line) return idx;
    }
    return null;
}

/// The first character of absolute line `abs` in `diff`, or null when the line
/// is empty or out of range. `+`/`-` mark a stageable change, ` ` a context
/// line, `@@` a hunk header.
fn lineLead(diff: []const u8, abs: usize) ?u8 {
    var idx: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= diff.len) : (i += 1) {
        if (i == diff.len or diff[i] == '\n') {
            if (idx == abs) return if (i > start) diff[start] else null;
            idx += 1;
            start = i + 1;
        }
    }
    return null;
}

/// The nearest stageable change line (`+`/`-`) to `from`, preferring the first
/// one at or below it (scanning down to `last`) and otherwise the closest one
/// above (scanning up to `first`). Returns `from` unchanged only when no change
/// remains anywhere in `[first, last]`. This keeps the cursor on an actionable
/// line so repeated `space` never stalls: on a context line it moves to the next
/// change; when the change just staged was the last one below, it falls back to
/// the changes still waiting above.
fn nearestStageableLine(diff: []const u8, from: usize, first: usize, last: usize) usize {
    var down = from;
    while (down <= last) : (down += 1) {
        const c = lineLead(diff, down) orelse continue;
        if (c == '+' or c == '-') return down;
    }
    var up = from;
    while (up > first) {
        up -= 1;
        const c = lineLead(diff, up) orelse continue;
        if (c == '+' or c == '-') return up;
    }
    return from;
}

/// After a line stage/discard, move the cursor onto the nearest remaining change
/// so repeated `space`/`d` keeps flowing instead of stalling on a context line.
/// A no-op when the kept cursor already sits on a change (the common case where
/// the next change shifts straight up under it).
fn advanceToNextStageable(app: *App) void {
    const target = nearestStageableLine(app.staging_diff, app.staging_cursor, stagingFirstLine(app), stagingLastLine(app));
    if (target == app.staging_cursor) return;
    app.staging_cursor = target;
    scrollToStagingCursor(app);
}

/// After a whole-hunk stage/discard, move the cursor onto the nearest remaining
/// hunk's `@@` header (the next one below, else the last one above) so repeated
/// `space`/`d` keeps staging hunk by hunk. Staging the first hunk is a no-op (the
/// next hunk's header shifts up to the same index); staging a lower hunk would
/// otherwise strand the cursor on the trailing context of a hunk above.
fn advanceToNextHunk(app: *App) void {
    const parsed = app.staging orelse return;
    if (parsed.hunks.len == 0) return;
    const target = nearestHunkHeader(parsed.hunks, app.staging_cursor);
    if (target == app.staging_cursor) return;
    app.staging_cursor = target;
    scrollToStagingCursor(app);
}

/// The `@@` header line of the nearest hunk to `from`: the first hunk at or below
/// it, else the last hunk above. `hunks` must be non-empty and ordered.
fn nearestHunkHeader(hunks: []const diff_mod.Hunk, from: usize) usize {
    for (hunks) |h| {
        if (h.start_line >= from) return h.start_line;
    }
    return hunks[hunks.len - 1].start_line;
}

/// The selected body lines of `hunk` (indices from its first line after `@@`):
/// the cursor alone, or the range back to the anchor, clamped into the hunk.
/// Only meaningful when the cursor is not on the `@@` header itself.
const Selection = struct { lo: usize, hi: usize };

fn selectionInHunk(app: *const App, hunk: diff_mod.Hunk) Selection {
    const lo_abs = @min(app.staging_anchor orelse app.staging_cursor, app.staging_cursor);
    const hi_abs = @max(app.staging_anchor orelse app.staging_cursor, app.staging_cursor);
    const body_first = hunk.start_line + 1;
    return .{ .lo = @max(lo_abs, body_first) - body_first, .hi = @min(hi_abs, hunk.end_line - 1) - body_first };
}

/// `space` on an untracked file. The `@@` header, or a selection covering every
/// line, is the whole file: a plain `git add`. Anything less is applied to the
/// index as a creation patch of just those lines (`git apply --cached`). The
/// lines come from `git diff --no-index`, which inside the repository has
/// already run git's line ending rules and clean filters, so the index gets
/// what `git add` would store. And `git apply` refuses if the file reached the
/// index meanwhile (staged elsewhere), instead of overwriting it. From then on
/// the file is an ordinary added file and the usual patch path takes over.
fn stageUntrackedSelection(app: *App, parsed: diff_mod.ParsedDiff, hunk_index: usize, on_header: bool, sel: Selection) !void {
    const whole = on_header or diff_mod.selectionCoversAllChanges(app.staging_diff, parsed, hunk_index, sel.lo, sel.hi);
    var result = if (whole) try app.git.stagePaths(&.{app.staging_path}) else blk: {
        const patch = diff_mod.buildNewFilePartialPatch(app.allocator, app.staging_diff, parsed, hunk_index, sel.lo, sel.hi) catch |err| switch (err) {
            error.EmptySelection => return app.setMessage("selection contains no change", .{}),
            error.InvalidHunk => return app.setMessage("could not build patch for this hunk", .{}),
            else => return err,
        };
        defer app.allocator.free(patch);
        break :blk try app.git.applyPatch(patch, false);
    };
    defer result.deinit(app.allocator);
    if (!result.ok()) {
        const stderr = std.mem.trim(u8, result.stderr, " \t\r\n");
        try app.setMessage("stage failed: {s}", .{if (stderr.len > 0) stderr else "git error"});
        // It may have been staged elsewhere: show the file as it stands now.
        app.refreshFilePaths(&.{app.staging_path}) catch {};
        return reloadStagingAfterEdit(app);
    }
    try app.setMessage("staged {s}", .{if (on_header) "hunk" else "selection"});
    app.staging_anchor = null;
    app.refreshFilePaths(&.{app.staging_path}) catch {};
    try reloadStagingAfterEdit(app);
    if (on_header) advanceToNextHunk(app) else advanceToNextStageable(app);
}

pub fn applyStagingSelection(app: *App) !void {
    const parsed = app.staging orelse return;
    if (parsed.hunks.len == 0) {
        try app.setMessage("no changes to stage", .{});
        return;
    }
    const hunk_index = stagingHunkAt(app, app.staging_cursor) orelse {
        try app.setMessage("move the cursor onto a change", .{});
        return;
    };
    const hunk = parsed.hunks[hunk_index];
    // Whether the cursor was on the `@@` header (whole-hunk stage) — captured
    // before the reload clamps the cursor, since it drives the message scope and
    // whether we auto-advance to the next change afterwards.
    const on_header = app.staging_cursor == hunk.start_line;
    const sel: Selection = if (on_header) .{ .lo = 0, .hi = 0 } else selectionInHunk(app, hunk);

    // An untracked file's first stage writes the picked lines as its content.
    if (app.staging_untracked and !app.staging_staged_view)
        return stageUntrackedSelection(app, parsed, hunk_index, on_header, sel);

    // Unstaging part of a newly added file: its staged diff has no old side, so
    // the usual reverse patch fails ("new file depends on old contents").
    // Remove the selected lines from the index with a forward patch instead or,
    // when every line is selected, take the whole hunk, which takes the file out
    // of the index (untracked again) rather than leaving it there empty.
    const new_file_unstage = app.staging_staged_view and !on_header and diff_mod.isNewFileDiff(app.staging_diff, parsed);
    const whole = on_header or (new_file_unstage and diff_mod.selectionCoversAllChanges(app.staging_diff, parsed, hunk_index, sel.lo, sel.hi));
    var reverse = app.staging_staged_view;

    // On the `@@` header line, stage the whole hunk; otherwise the lines.
    const patch = if (whole)
        try diff_mod.buildHunkPatch(app.allocator, app.staging_diff, parsed, hunk_index)
    else if (new_file_unstage) blk: {
        reverse = false;
        break :blk diff_mod.buildNewFileDiscardPatch(app.allocator, app.staging_diff, parsed, hunk_index, sel.lo, sel.hi) catch |err| switch (err) {
            error.EmptySelection => {
                try app.setMessage("selection contains no change", .{});
                return;
            },
            error.NoNewlineHunk => {
                try app.setMessage("unstage the whole hunk for no-newline changes (enter on @@)", .{});
                return;
            },
            error.InvalidHunk => {
                try app.setMessage("could not build patch for this hunk", .{});
                return;
            },
            else => return err,
        };
    } else blk: {
        const lo = sel.lo;
        const hi = sel.hi;
        break :blk diff_mod.buildLinePatch(app.allocator, app.staging_diff, parsed, hunk_index, lo, hi, app.staging_staged_view) catch |err| switch (err) {
            error.EmptySelection => {
                try app.setMessage("selection contains no change", .{});
                return;
            },
            error.NoNewlineHunk => {
                try app.setMessage("stage the whole hunk for no-newline changes (enter on @@)", .{});
                return;
            },
            error.InvalidHunk => {
                try app.setMessage("could not build patch for this hunk", .{});
                return;
            },
            else => return err,
        };
    };
    defer app.allocator.free(patch);

    var result = try app.git.applyPatch(patch, reverse);
    defer result.deinit(app.allocator);
    if (!result.ok()) {
        const stderr = std.mem.trim(u8, result.stderr, " \t\r\n");
        try app.setMessage("apply failed: {s}", .{if (stderr.len > 0) stderr else "git apply error"});
        return;
    }
    const verb = if (app.staging_staged_view) "unstaged" else "staged";
    const scope = if (on_header) "hunk" else "selection";
    try app.setMessage("{s} {s}", .{ verb, scope });
    app.staging_anchor = null;
    // Staging a line only touches this file's index entry, so reload just its
    // row. Keep the cursor where it is so repeated space keeps staging the lines
    // that shift up into its position, and don't flip to the other side when
    // this one empties.
    app.refreshFilePaths(&.{app.staging_path}) catch {};
    try reloadStagingAfterEdit(app);
    // Keep the cursor on an actionable spot so repeated `space` flows on instead
    // of stalling: a line stage moves to the next change (context between changes,
    // or the last change below now gone, would otherwise strand it); a whole-hunk
    // stage moves to the next hunk header, staying in the hunk-level workflow.
    if (on_header) advanceToNextHunk(app) else advanceToNextStageable(app);
}

/// `d` in the staging view: discard the change under the cursor instead of
/// staging it. Selection works exactly like `space` — on a `@@` header the
/// whole hunk goes, otherwise the selected line(s). The active side decides the
/// target: on the unstaged side the change is dropped from the working tree; on
/// the staged side it is dropped from both the index and the working tree, so it
/// is gone entirely. Immediate by default, like `space`; with
/// `skip_confirm.discard_selection = false` it asks first.
pub fn discardStagingSelection(app: *App) !void {
    const parsed = app.staging orelse return;
    if (parsed.hunks.len == 0) {
        try app.setMessage("no changes to discard", .{});
        return;
    }
    const hunk_index = stagingHunkAt(app, app.staging_cursor) orelse {
        try app.setMessage("move the cursor onto a change", .{});
        return;
    };
    const hunk = parsed.hunks[hunk_index];
    const whole_hunk = app.staging_cursor == hunk.start_line;
    // An untracked file's only hunk is all of it: discarding that deletes the
    // file, and git keeps no copy of untracked content. Leave that to the Files
    // panel's discard menu.
    if (app.staging_untracked and whole_hunk)
        return app.setMessage("this would delete the untracked file; use d in the Files panel", .{});

    // The discard patch is oriented against the current file state (the working
    // tree on the unstaged side, the index on the staged side), which already
    // holds the additions — the orientation `buildLinePatch` produces with
    // `reverse = true`. Reverse-applying it then removes the change; the whole
    // hunk is copied verbatim.
    // A partial discard of a new file needs a forward-applied modification patch:
    // a new file has no old side, so reverse-applying a normal patch fails with
    // "new file ... depends on old contents". The whole-hunk case is unaffected
    // (reversing the full creation just removes the file).
    var forward = false;
    const patch = if (whole_hunk)
        try diff_mod.buildHunkPatch(app.allocator, app.staging_diff, parsed, hunk_index)
    else blk: {
        const lo_abs = @min(app.staging_anchor orelse app.staging_cursor, app.staging_cursor);
        const hi_abs = @max(app.staging_anchor orelse app.staging_cursor, app.staging_cursor);
        const body_first = hunk.start_line + 1;
        const lo = (@max(lo_abs, body_first)) - body_first;
        const hi = (@min(hi_abs, hunk.end_line - 1)) - body_first;
        const new_file = diff_mod.isNewFileDiff(app.staging_diff, parsed);
        forward = new_file;
        const built = if (new_file)
            diff_mod.buildNewFileDiscardPatch(app.allocator, app.staging_diff, parsed, hunk_index, lo, hi)
        else
            diff_mod.buildLinePatch(app.allocator, app.staging_diff, parsed, hunk_index, lo, hi, true);
        break :blk built catch |err| switch (err) {
            error.EmptySelection => {
                try app.setMessage("selection contains no change", .{});
                return;
            },
            error.NoNewlineHunk => {
                try app.setMessage("discard the whole hunk for no-newline changes (enter on @@)", .{});
                return;
            },
            error.InvalidHunk => {
                try app.setMessage("could not build patch for this hunk", .{});
                return;
            },
            else => return err,
        };
    };
    if (!app.shouldSkipConfirm(.discard_selection)) {
        // Opt-in prompt: it owns the patch from here, so a background reload of
        // the staging diff (an external edit) cannot change what `y` discards.
        app.setConfirmTarget(.{ .discard = .{
            .patch = patch,
            .origin = .staging,
            .staged = app.staging_staged_view,
            .whole_hunk = whole_hunk,
            .forward = forward,
        } });
        return app.requestConfirmation(.discard_selection, "confirm discard {s}", .{if (whole_hunk) "hunk" else "selected lines"});
    }
    defer app.allocator.free(patch);
    return applyStagingDiscard(app, patch, app.staging_staged_view, whole_hunk, forward);
}

/// `y` on the staging view's discard prompt: apply the captured patch, unless
/// the view closed or switched sides while the prompt was open (then the patch
/// no longer describes what is on screen, so nothing is discarded).
pub fn confirmStagingDiscard(app: *App, d: app_mod.ConfirmTarget.Discard) !void {
    if (!app.staging_active or app.staging_staged_view != d.staged)
        return app.setMessage("the staging view changed; nothing was discarded", .{});
    return applyStagingDiscard(app, d.patch, d.staged, d.whole_hunk, d.forward);
}

/// Apply a discard built by `discardStagingSelection`, then refresh the view and
/// move the cursor on.
fn applyStagingDiscard(app: *App, patch: []const u8, staged: bool, whole_hunk: bool, forward: bool) !void {
    var result = if (forward)
        try app.git.discardForwardPatch(patch, staged)
    else
        try app.git.discardStagingPatch(patch, staged);
    defer result.deinit(app.allocator);
    if (!result.ok()) {
        const stderr = std.mem.trim(u8, result.stderr, " \t\r\n");
        try app.setMessage("discard failed: {s}", .{if (stderr.len > 0) stderr else "git apply error"});
        return;
    }
    const scope = if (whole_hunk) "hunk" else "selection";
    try app.setMessage("discarded {s}", .{scope});
    app.staging_anchor = null;
    // Discarding rewrites this file in the working tree (and, on the staged
    // side, the index), so reload its row and the staging diff. Keep the cursor
    // put so repeated `d` keeps discarding whatever shifts into its position,
    // and don't flip to the other side when this one empties.
    app.refreshFilePaths(&.{app.staging_path}) catch {};
    try reloadStagingAfterEdit(app);
    // Same as a stage: keep the cursor on an actionable spot so repeated `d`
    // flows on — the next change for a line discard, the next hunk header for a
    // whole-hunk discard — instead of stranding on a context line.
    if (whole_hunk) advanceToNextHunk(app) else advanceToNextStageable(app);
}

pub fn closeStaging(app: *App) !void {
    if (app.staging_patch_mode) return patch_mod.closePatchLineView(app);
    clearStaging(app);
    app.focus = .files;
    app.resetMainView();
    try app.updatePreview();
}

pub fn clearStaging(app: *App) void {
    app.staging_patch_mode = false;
    if (app.staging) |*parsed| parsed.deinit(app.allocator);
    app.staging = null;
    app.allocator.free(app.staging_diff);
    app.staging_diff = &.{};
    app.allocator.free(app.staging_other_diff);
    app.staging_other_diff = &.{};
    app.allocator.free(app.staging_path);
    app.staging_path = &.{};
    app.staging_active = false;
    app.staging_staged_view = false;
    app.staging_untracked = false;
    app.staging_cursor = 0;
    app.staging_anchor = null;
}

// --- File-list staging: optimistic toggles flushed to git off the UI thread ---

/// Space in the Files panel: stage/unstage a whole directory in tree view when
/// the cursor is on one, otherwise the selected file.
pub fn toggleSelectedFileStaged(app: *App) !void {
    // A multi-range (flat list) stages/unstages every selected file at once.
    if (app.rangeActive() and !app.tree_view) return toggleRangeStaged(app);
    if (app.tree_view) {
        if (app.treeSelectedRow()) |row| {
            if (row.is_dir) return app.toggleDirStaged(row.path);
        }
    }
    return toggleFileStaged(app);
}

/// Stage/unstage every file in the active range. If any is unstaged the whole
/// range is staged; otherwise it's unstaged (mirrors the single-file toggle).
fn toggleRangeStaged(app: *App) !void {
    const b = app.rangeBounds() orelse return toggleFileStaged(app);
    // Collect the range's paths up front (staging mutates the model, which would
    // otherwise shift the visible ordinals mid-loop). queueStageOp dupes paths.
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(app.allocator);
    var any_unstaged = false;
    var ord: usize = 0;
    for (app.data.files) |file| {
        if (!app.fileMatchesFilter(file)) continue;
        defer ord += 1;
        if (ord >= b.lo and ord <= b.hi and !file.conflict) {
            try paths.append(app.allocator, file.path);
            if (file.has_unstaged) any_unstaged = true;
        }
    }
    for (paths.items) |p| try queueStageOp(app, p, any_unstaged);
    app.clearRange();
}

/// Optimistically flip the staged/unstaged state of the matching files in the
/// in-memory model so the list reflects the change the instant the key is
/// pressed; the async `git status` refresh that follows reconciles it with
/// reality (a full replace — no merge). `paths == null` means every file
/// (stage/unstage all with no filter active). Statuses with no well-defined
/// instant transition are left untouched. Files are mutated in place — never
/// reordered or removed — so selection holds.
pub fn applyOptimisticStage(app: *App, stage: bool, paths: ?[]const []const u8) void {
    for (app.data.files) |*file| {
        if (paths) |ps| {
            var match = false;
            for (ps) |p| {
                if (std.mem.eql(u8, file.path, p)) {
                    match = true;
                    break;
                }
            }
            if (!match) continue;
        }
        const new_status = if (stage)
            model.optimisticStage(file.short_status)
        else
            model.optimisticUnstage(file.short_status);
        if (new_status) |ns| model.setStatusFields(file, ns);
    }
    // A display filter (e.g. "unstaged only") may now hide a just-staged file;
    // keep the selection index in range until the refresh re-anchors by path.
    app.clampSelections();
}

pub fn toggleFileStaged(app: *App) !void {
    const file = app.selectedFile() orelse {
        try app.setMessage("no file selected", .{});
        return;
    };
    if (file.conflict) return app.startConflictResolveMenu();
    if (file.has_unstaged) return queueStageOp(app, file.path, true);
    if (file.has_staged) return queueStageOp(app, file.path, false);
    try app.setMessage("file has no staged or unstaged changes", .{});
}

/// Record a stage (`true`) or unstage (`false`) of `path`: update the model
/// optimistically for instant feedback and remember the desired state. The
/// actual `git add`/`git reset` is flushed off the UI thread by the loop (see
/// `tryFlushStaging`), coalesced with any other rapid toggles, so input never
/// blocks on git. Re-toggling a path just overwrites its desired state.
pub fn queueStageOp(app: *App, path: []const u8, stage: bool) !void {
    // Record the pending state before touching the model, and own the key
    // before it enters the map: inserting the borrowed `path` and copying it
    // afterwards would leave the map holding a key it does not own (freed later
    // as if it did) if the copy failed.
    if (app.stage_pending.getPtr(path)) |pending| {
        pending.* = stage;
    } else {
        const owned = try app.allocator.dupe(u8, path);
        errdefer app.allocator.free(owned);
        try app.stage_pending.put(app.allocator, owned, stage);
    }
    applyOptimisticStage(app, stage, &[_][]const u8{path});
    // Drop any background worktree snapshot started before this change so it
    // can't clobber the optimistic state with the pre-toggle index.
    app.refresh_generation +%= 1;
}

/// TUI-loop hook: if any stage toggles are pending and the mutation worker is
/// free, drain them into one `git add`/`git reset` batch and queue it. Called
/// every loop iteration; a no-op when nothing is pending or a mutation is
/// already in flight (then it runs after that finishes).
pub fn tryFlushStaging(app: *App) void {
    if (app.stage_pending.count() == 0 and app.stage_all_pending == null) return;
    if (app.foregroundBusy()) return;
    var add: std.ArrayList([]const u8) = .empty;
    defer add.deinit(app.allocator);
    var reset: std.ArrayList([]const u8) = .empty;
    defer reset.deinit(app.allocator);
    var it = app.stage_pending.iterator();
    while (it.next()) |e| {
        (if (e.value_ptr.*) &add else &reset).append(app.allocator, e.key_ptr.*) catch return;
    }
    // requestMutation deep-copies the lists, so the pending keys can be freed.
    app.requestMutation(.{ .stage_batch = .{ .all = app.stage_all_pending, .add = add.items, .reset = reset.items } }, .{ .gerund = "staging", .refresh = App.Refresh.files }, "staged", .{}) catch return;
    clearStagePending(app);
    app.stage_all_pending = null;
}

pub fn clearStagePending(app: *App) void {
    var it = app.stage_pending.iterator();
    while (it.next()) |e| app.allocator.free(e.key_ptr.*);
    app.stage_pending.clearRetainingCapacity();
}

/// Record a stage/unstage-all (`a`): update the model optimistically and set the
/// pending all-op, which the loop flushes off-thread. Supersedes any per-path
/// pending (the all-op is the new baseline for every file).
pub fn queueStageAll(app: *App, stage: bool) void {
    applyOptimisticStage(app, stage, null);
    clearStagePending(app);
    app.stage_all_pending = stage;
    app.refresh_generation +%= 1;
}

pub fn toggleAllStaged(app: *App) !void {
    // Like the per-file toggle, this only updates the model optimistically and
    // queues the work; the loop flushes it off the UI thread so `a` is
    // non-blocking too. A filter narrows it to the visible paths (a per-path
    // batch); unfiltered, it uses the efficient `git add -A` / `git reset`.
    if (app.visibleUnstagedCount() > 0) {
        if (app.anyFileFilterActive()) {
            var paths: std.ArrayList([]const u8) = .empty;
            defer paths.deinit(app.allocator);
            try app.collectVisiblePaths(&paths, .unstaged);
            for (paths.items) |p| try queueStageOp(app, p, true);
            return;
        }
        queueStageAll(app, true);
        return;
    }
    if (app.visibleStagedCount() > 0) {
        if (app.anyFileFilterActive()) {
            var paths: std.ArrayList([]const u8) = .empty;
            defer paths.deinit(app.allocator);
            try app.collectVisiblePaths(&paths, .staged);
            for (paths.items) |p| try queueStageOp(app, p, false);
            return;
        }
        queueStageAll(app, false);
        return;
    }
    try app.setMessage("no visible files to stage", .{});
}

test "nearestStageableLine prefers the next change below, else falls back above" {
    // A hunk with two changes separated by a context line (the shape that used
    // to strand the cursor on the context line after a stage).
    const diff =
        "@@ -1,3 +1,3 @@\n" ++ // 0: header
        " a\n" ++ //             1: context
        "-b\n" ++ //             2: change
        " c\n" ++ //             3: context
        "-d\n" ++ //             4: change
        " e\n"; //               5: context
    const first: usize = 0;
    const last: usize = 5;

    // From the header, the first change below is line 2.
    try std.testing.expectEqual(@as(usize, 2), nearestStageableLine(diff, 0, first, last));
    // Sitting on a change is a no-op (the shifted-up change already landed here).
    try std.testing.expectEqual(@as(usize, 2), nearestStageableLine(diff, 2, first, last));
    // On the context between the changes, skip down to the next change.
    try std.testing.expectEqual(@as(usize, 4), nearestStageableLine(diff, 3, first, last));
    // On trailing context past the last change, fall back UP to the change above
    // (the case where the change just staged was the last one below).
    try std.testing.expectEqual(@as(usize, 4), nearestStageableLine(diff, 5, first, last));

    // No change anywhere (all context): keep the position.
    const ctx = "@@ -1,1 +1,1 @@\n a\n b\n";
    try std.testing.expectEqual(@as(usize, 2), nearestStageableLine(ctx, 2, 0, 2));
}

test "nearestHunkHeader picks the next hunk header below, else the last above" {
    // Two hunks: headers at line 4 and line 10.
    const hunks = [_]diff_mod.Hunk{
        .{ .start = 0, .end = 0, .start_line = 4, .end_line = 10 },
        .{ .start = 0, .end = 0, .start_line = 10, .end_line = 16 },
    };
    // On the first header: stays (a first-hunk stage lands the next header here).
    try std.testing.expectEqual(@as(usize, 4), nearestHunkHeader(&hunks, 4));
    // Between headers: jump down to the second hunk's header.
    try std.testing.expectEqual(@as(usize, 10), nearestHunkHeader(&hunks, 6));
    // Past the last header (staged the last hunk, only earlier ones remain):
    // fall back UP to the last header rather than strand on trailing context.
    try std.testing.expectEqual(@as(usize, 10), nearestHunkHeader(&hunks, 14));
}

test "lineLead reads the leading char of each diff line" {
    const diff = "@@ -1,2 +1,2 @@\n a\n+x\n";
    try std.testing.expectEqual(@as(?u8, '@'), lineLead(diff, 0));
    try std.testing.expectEqual(@as(?u8, ' '), lineLead(diff, 1));
    try std.testing.expectEqual(@as(?u8, '+'), lineLead(diff, 2));
    try std.testing.expectEqual(@as(?u8, null), lineLead(diff, 9)); // out of range
}
