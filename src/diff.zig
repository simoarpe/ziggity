const std = @import("std");

/// A single hunk within a unified diff, located by byte offsets and line
/// indices into the original diff text (no copies are made).
pub const Hunk = struct {
    /// Byte range of the hunk body, starting at its `@@` line.
    start: usize,
    end: usize,
    /// Line indices (0-based) of the hunk's first and one-past-last lines.
    start_line: usize,
    end_line: usize,
};

/// A unified diff split into its file header (everything before the first
/// `@@` line) and its hunks. Hunks reference the source `diff` slice.
pub const ParsedDiff = struct {
    /// The header occupies `diff[0..header_end)`.
    header_end: usize,
    hunks: []Hunk,

    pub fn deinit(self: *ParsedDiff, allocator: std.mem.Allocator) void {
        allocator.free(self.hunks);
        self.* = undefined;
    }
};

/// Parse a unified diff (as produced by `git diff`) into its header and hunks.
pub fn parse(allocator: std.mem.Allocator, diff: []const u8) !ParsedDiff {
    var hunks: std.ArrayList(Hunk) = .empty;
    errdefer hunks.deinit(allocator);

    var header_end: ?usize = null;
    var line_start: usize = 0;
    var line_index: usize = 0;
    var open_start: ?usize = null;
    var open_line: usize = 0;

    var i: usize = 0;
    while (i <= diff.len) : (i += 1) {
        const at_eol = i == diff.len or diff[i] == '\n';
        if (!at_eol) continue;

        const line = diff[line_start..i];
        if (std.mem.startsWith(u8, line, "@@")) {
            if (header_end == null) header_end = line_start;
            if (open_start) |start| {
                try hunks.append(allocator, .{
                    .start = start,
                    .end = line_start,
                    .start_line = open_line,
                    .end_line = line_index,
                });
            }
            open_start = line_start;
            open_line = line_index;
        }

        line_start = i + 1;
        line_index += 1;
    }

    if (open_start) |start| {
        try hunks.append(allocator, .{
            .start = start,
            .end = diff.len,
            .start_line = open_line,
            .end_line = if (diff.len > 0 and diff[diff.len - 1] == '\n') line_index - 1 else line_index,
        });
    }

    return .{
        .header_end = header_end orelse diff.len,
        .hunks = try hunks.toOwnedSlice(allocator),
    };
}

/// The 1-based line of the new (post-image) file that diff line `target` (a
/// 0-based line index into `diff`) corresponds to, for opening an editor
/// there. A context or added line maps to itself; a removed line maps to the
/// line that now sits where it was. A file-header or `@@` line maps to the
/// first changed line after it. Null when no hunk line is found (e.g. the text
/// is not a diff). Understands combined (`@@@`) diffs too.
pub fn newFileLineAt(diff: []const u8, target: usize) ?usize {
    var in_hunk = false;
    var cols: usize = 1; // prefix columns: 1, or one per parent in a combined diff
    var new_no: usize = 0;
    var idx: usize = 0;
    var it = std.mem.splitScalar(u8, diff, '\n');
    while (it.next()) |line| : (idx += 1) {
        if (std.mem.startsWith(u8, line, "@@")) {
            var ats: usize = 0;
            while (ats < line.len and line[ats] == '@') ats += 1;
            const plus = std.mem.indexOf(u8, line, " +") orelse {
                in_hunk = false;
                continue;
            };
            var end = plus + 2;
            while (end < line.len and std.ascii.isDigit(line[end])) end += 1;
            new_no = std.fmt.parseInt(usize, line[plus + 2 .. end], 10) catch {
                in_hunk = false;
                continue;
            };
            cols = ats - 1;
            in_hunk = true;
            continue;
        }
        if (std.mem.startsWith(u8, line, "diff ")) {
            in_hunk = false;
            continue;
        }
        if (!in_hunk or line.len == 0 or line[0] == '\\') continue;
        const prefix = line[0..@min(cols, line.len)];
        const removed = std.mem.indexOfScalar(u8, prefix, '-') != null;
        const added = std.mem.indexOfScalar(u8, prefix, '+') != null;
        if (idx == target or (idx > target and (removed or added))) return @max(new_no, 1);
        if (!removed) new_no += 1;
    }
    return null;
}

/// Build a single-hunk patch (file header + one hunk) suitable for
/// `git apply --cached`. Caller owns the returned slice.
pub fn buildHunkPatch(allocator: std.mem.Allocator, diff: []const u8, parsed: ParsedDiff, hunk_index: usize) ![]u8 {
    if (hunk_index >= parsed.hunks.len) return error.InvalidHunk;
    const hunk = parsed.hunks[hunk_index];
    const header = diff[0..parsed.header_end];
    const body = diff[hunk.start..hunk.end];
    const patch = try allocator.alloc(u8, header.len + body.len);
    @memcpy(patch[0..header.len], header);
    @memcpy(patch[header.len..], body);
    return patch;
}

/// The old-side start line from a hunk's `@@ -A,B +C,D @@` header.
fn parseOldStart(at_line: []const u8) ?usize {
    const dash = std.mem.indexOfScalar(u8, at_line, '-') orelse return null;
    var i = dash + 1;
    var value: usize = 0;
    var any = false;
    while (i < at_line.len and at_line[i] >= '0' and at_line[i] <= '9') : (i += 1) {
        value = value * 10 + (at_line[i] - '0');
        any = true;
    }
    return if (any) value else null;
}

/// Build a patch that stages/unstages only the selected lines within one hunk.
/// `sel_first`/`sel_last` are inclusive 0-based indices over the hunk's body
/// lines (excluding the `@@` header). Unselected additions are dropped and
/// unselected deletions become context, then the header counts are recomputed.
/// Returns error.EmptySelection if the selection contains no +/- change.
pub fn buildLinePatch(
    allocator: std.mem.Allocator,
    diff: []const u8,
    parsed: ParsedDiff,
    hunk_index: usize,
    sel_first: usize,
    sel_last: usize,
    /// True when building a patch to *unstage* (reverse-apply to the index)
    /// rather than stage. The unselected-line handling is mirrored: against the
    /// index, unselected additions are present (become context) and unselected
    /// deletions are absent (dropped) — the opposite of the staging direction.
    reverse: bool,
) ![]u8 {
    if (hunk_index >= parsed.hunks.len) return error.InvalidHunk;
    const hunk = parsed.hunks[hunk_index];
    const header = diff[0..parsed.header_end];
    const hunk_text = diff[hunk.start..hunk.end];
    const nl = std.mem.indexOfScalar(u8, hunk_text, '\n') orelse return error.InvalidHunk;
    const old_start = parseOldStart(hunk_text[0..nl]) orelse return error.InvalidHunk;

    var body: std.Io.Writer.Allocating = .init(allocator);
    defer body.deinit();
    const w = &body.writer;

    var old_count: usize = 0;
    var new_count: usize = 0;
    var changed = false;

    var lines = std.mem.splitScalar(u8, hunk_text[nl + 1 ..], '\n');
    var j: usize = 0;
    while (lines.next()) |line| : (j += 1) {
        if (line.len == 0) break; // trailing element after the final newline
        const selected = j >= sel_first and j <= sel_last;
        switch (line[0]) {
            ' ' => {
                try w.print("{s}\n", .{line});
                old_count += 1;
                new_count += 1;
            },
            '-' => {
                if (selected) {
                    try w.print("{s}\n", .{line});
                    old_count += 1;
                    changed = true;
                } else if (reverse) {
                    // Unstaging: this deletion is not in the index — drop it.
                } else {
                    // Staging: keep the unselected deletion as context.
                    try w.print(" {s}\n", .{line[1..]});
                    old_count += 1;
                    new_count += 1;
                }
            },
            '+' => {
                if (selected) {
                    try w.print("{s}\n", .{line});
                    new_count += 1;
                    changed = true;
                } else if (reverse) {
                    // Unstaging: this addition is in the index — keep as context.
                    try w.print(" {s}\n", .{line[1..]});
                    old_count += 1;
                    new_count += 1;
                }
                // Staging: unselected additions are dropped.
            },
            // A `\ No newline at end of file` marker can't be re-placed
            // correctly when only part of the hunk is taken; building a valid
            // partial patch here is ambiguous, so refuse and let the caller
            // suggest staging the whole hunk (which copies it verbatim).
            '\\' => return error.NoNewlineHunk,
            else => try w.print("{s}\n", .{line}),
        }
    }

    if (!changed) return error.EmptySelection;

    const body_bytes = try body.toOwnedSlice();
    defer allocator.free(body_bytes);

    var patch: std.Io.Writer.Allocating = .init(allocator);
    errdefer patch.deinit();
    try patch.writer.writeAll(header);
    try patch.writer.print("@@ -{d},{d} +{d},{d} @@\n", .{ old_start, old_count, old_start, new_count });
    try patch.writer.writeAll(body_bytes);
    return patch.toOwnedSlice();
}

/// Whether the body lines `sel_first..sel_last` of a hunk cover every change
/// line (`+`/`-`) in it, i.e. selecting them is the same as taking the whole
/// hunk.
pub fn selectionCoversAllChanges(diff: []const u8, parsed: ParsedDiff, hunk_index: usize, sel_first: usize, sel_last: usize) bool {
    if (hunk_index >= parsed.hunks.len) return false;
    const hunk = parsed.hunks[hunk_index];
    const hunk_text = diff[hunk.start..hunk.end];
    const nl = std.mem.indexOfScalar(u8, hunk_text, '\n') orelse return false;
    var lines = std.mem.splitScalar(u8, hunk_text[nl + 1 ..], '\n');
    var j: usize = 0;
    while (lines.next()) |line| : (j += 1) {
        if (line.len == 0) break;
        if ((line[0] == '+' or line[0] == '-') and (j < sel_first or j > sel_last)) return false;
    }
    return true;
}

/// The text of the selected added lines of a new file's hunk (body lines
/// `sel_first..sel_last`), in order: what the file holds if only those lines
/// are kept. Each line keeps its newline, except a selected last line that git
/// marks `\ No newline at end of file`. Unlike a partial patch, plain content
/// has no trouble with that marker.
pub fn selectedAddedContent(allocator: std.mem.Allocator, diff: []const u8, parsed: ParsedDiff, hunk_index: usize, sel_first: usize, sel_last: usize) ![]u8 {
    if (hunk_index >= parsed.hunks.len) return error.InvalidHunk;
    const hunk = parsed.hunks[hunk_index];
    const hunk_text = diff[hunk.start..hunk.end];
    const nl = std.mem.indexOfScalar(u8, hunk_text, '\n') orelse return error.InvalidHunk;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var took_previous = false; // whether the line before a `\` marker was kept
    var any = false;
    var lines = std.mem.splitScalar(u8, hunk_text[nl + 1 ..], '\n');
    var j: usize = 0;
    while (lines.next()) |line| : (j += 1) {
        if (line.len == 0) break; // trailing element after the final newline
        switch (line[0]) {
            '+' => {
                took_previous = j >= sel_first and j <= sel_last;
                if (took_previous) {
                    any = true;
                    try out.appendSlice(allocator, line[1..]);
                    try out.append(allocator, '\n');
                }
            },
            '\\' => if (took_previous) {
                _ = out.pop(); // the kept last line has no newline in the file
            },
            // A new file's hunk is all additions.
            else => return error.InvalidHunk,
        }
    }
    if (!any) return error.EmptySelection;
    return out.toOwnedSlice(allocator);
}

/// A creation patch holding only the selected added lines of a new file's
/// hunk (see `selectedAddedContent`), for the first partial stage of an
/// untracked file: applied with `git apply --cached`, it makes the file's index
/// entry exactly those lines. The header's `new file mode` carries over (so an
/// executable stays one); its `index` line is dropped, since its hash names the
/// whole file. Unlike `buildLinePatch` it handles git's `\ No newline at end
/// of file` marker: the marker follows the last line only when that line is
/// the file's real last line.
pub fn buildNewFilePartialPatch(allocator: std.mem.Allocator, diff: []const u8, parsed: ParsedDiff, hunk_index: usize, sel_first: usize, sel_last: usize) ![]u8 {
    const content = try selectedAddedContent(allocator, diff, parsed, hunk_index, sel_first, sel_last);
    defer allocator.free(content);
    var patch: std.Io.Writer.Allocating = .init(allocator);
    errdefer patch.deinit();
    const w = &patch.writer;
    var header = std.mem.splitScalar(u8, diff[0..parsed.header_end], '\n');
    while (header.next()) |line| {
        if (line.len == 0 or std.mem.startsWith(u8, line, "index ")) continue;
        try w.print("{s}\n", .{line});
    }
    const ends_with_newline = content[content.len - 1] == '\n';
    const body = if (ends_with_newline) content[0 .. content.len - 1] else content;
    try w.print("@@ -0,0 +1,{d} @@\n", .{std.mem.count(u8, body, "\n") + 1});
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| try w.print("+{s}\n", .{line});
    if (!ends_with_newline) try w.writeAll("\\ No newline at end of file\n");
    return patch.toOwnedSlice();
}

/// Whether `diff`'s header describes a newly added file (`new file mode` /
/// `--- /dev/null`). Such a diff has no old side, so a partial discard cannot be
/// expressed as a reverse patch (see `buildNewFileDiscardPatch`).
pub fn isNewFileDiff(diff: []const u8, parsed: ParsedDiff) bool {
    const header = diff[0..parsed.header_end];
    var lines = std.mem.splitScalar(u8, header, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "new file mode")) return true;
        if (std.mem.eql(u8, line, "--- /dev/null")) return true;
    }
    return false;
}

/// Build a *forward*-apply patch that discards the selected added lines of a new
/// file. A new file's diff has no old side, so reverse-applying the normal
/// discard patch fails with "new file X depends on old contents": its context
/// lines reference content the `--- /dev/null` side says does not exist. Here the
/// file's current lines become the old side, the selected lines become deletions
/// and the rest context, and the header is rewritten as an ordinary
/// modification, so applying it forward simply removes the chosen lines.
pub fn buildNewFileDiscardPatch(
    allocator: std.mem.Allocator,
    diff: []const u8,
    parsed: ParsedDiff,
    hunk_index: usize,
    sel_first: usize,
    sel_last: usize,
) ![]u8 {
    if (hunk_index >= parsed.hunks.len) return error.InvalidHunk;
    const hunk = parsed.hunks[hunk_index];
    const header = diff[0..parsed.header_end];
    const hunk_text = diff[hunk.start..hunk.end];
    const nl = std.mem.indexOfScalar(u8, hunk_text, '\n') orelse return error.InvalidHunk;

    // The `+++ b/<path>` line names the file; reuse it to give the `---` side a
    // real path instead of /dev/null.
    var plus_path: ?[]const u8 = null;
    {
        var hl = std.mem.splitScalar(u8, header, '\n');
        while (hl.next()) |line| {
            if (std.mem.startsWith(u8, line, "+++ ")) {
                plus_path = line[4..]; // e.g. "b/f.txt"
                break;
            }
        }
    }

    // Body first, so the recomputed counts are known before the header is written.
    var body: std.Io.Writer.Allocating = .init(allocator);
    defer body.deinit();
    const bw = &body.writer;
    var old_count: usize = 0;
    var new_count: usize = 0;
    var changed = false;
    var lines = std.mem.splitScalar(u8, hunk_text[nl + 1 ..], '\n');
    var j: usize = 0;
    while (lines.next()) |line| : (j += 1) {
        if (line.len == 0) break; // trailing element after the final newline
        const selected = j >= sel_first and j <= sel_last;
        switch (line[0]) {
            '+' => {
                old_count += 1; // every added line exists in the file right now
                if (selected) {
                    try bw.print("-{s}\n", .{line[1..]}); // discard: delete it
                    changed = true;
                } else {
                    try bw.print(" {s}\n", .{line[1..]}); // keep: context
                    new_count += 1;
                }
            },
            // A partial patch can't reliably place a no-newline marker; let the
            // caller fall back to discarding the whole hunk.
            '\\' => return error.NoNewlineHunk,
            // A new-file diff is all additions; anything else is unexpected.
            else => return error.InvalidHunk,
        }
    }
    if (!changed) return error.EmptySelection;

    const body_bytes = try body.toOwnedSlice();
    defer allocator.free(body_bytes);

    var patch: std.Io.Writer.Allocating = .init(allocator);
    errdefer patch.deinit();
    const pw = &patch.writer;
    var hl = std.mem.splitScalar(u8, header, '\n');
    while (hl.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "new file mode")) continue; // drop
        if (std.mem.startsWith(u8, line, "index ")) continue; // drop (0000.. preimage)
        if (std.mem.startsWith(u8, line, "--- ")) {
            if (plus_path) |pp| {
                // pp is "b/<path>"; swap the leading "b" for "a".
                try pw.print("--- a{s}\n", .{pp[1..]});
            } else try pw.print("{s}\n", .{line});
            continue;
        }
        try pw.print("{s}\n", .{line});
    }
    const new_start: usize = if (new_count == 0) 0 else 1;
    try pw.print("@@ -1,{d} +{d},{d} @@\n", .{ old_count, new_start, new_count });
    try pw.writeAll(body_bytes);
    return patch.toOwnedSlice();
}

/// Build a forward (apply) patch from a file's full diff including only the body
/// lines for which `included[abs_line]` is true (`abs_line` is the 0-based line
/// index into `diff`). The file header is written once, then every hunk that
/// keeps at least one change, with `@@` counts recomputed. Unselected additions
/// are dropped and unselected deletions become context. Returns
/// `error.EmptySelection` if nothing is included, or `error.NoNewlineHunk` if a
/// partial selection would split a no-newline marker (caller should include the
/// whole hunk instead).
pub fn buildPartialFilePatch(
    allocator: std.mem.Allocator,
    diff: []const u8,
    parsed: ParsedDiff,
    included: []const bool,
) ![]u8 {
    const header = diff[0..parsed.header_end];
    var hunks_out: std.Io.Writer.Allocating = .init(allocator);
    defer hunks_out.deinit();
    var any_change = false;

    for (parsed.hunks) |hunk| {
        const hunk_text = diff[hunk.start..hunk.end];
        const nl = std.mem.indexOfScalar(u8, hunk_text, '\n') orelse continue;
        const old_start = parseOldStart(hunk_text[0..nl]) orelse continue;

        var body: std.Io.Writer.Allocating = .init(allocator);
        defer body.deinit();
        const w = &body.writer;
        var old_count: usize = 0;
        var new_count: usize = 0;
        var changed = false;

        // Absolute diff-line index of this hunk's first body line.
        const body_first_abs = hunk.start_line + 1;
        var lines = std.mem.splitScalar(u8, hunk_text[nl + 1 ..], '\n');
        var j: usize = 0;
        while (lines.next()) |line| : (j += 1) {
            if (line.len == 0) break; // trailing element after the final newline
            const abs = body_first_abs + j;
            const sel = abs < included.len and included[abs];
            switch (line[0]) {
                ' ' => {
                    try w.print("{s}\n", .{line});
                    old_count += 1;
                    new_count += 1;
                },
                '-' => {
                    if (sel) {
                        try w.print("{s}\n", .{line});
                        old_count += 1;
                        changed = true;
                    } else {
                        try w.print(" {s}\n", .{line[1..]});
                        old_count += 1;
                        new_count += 1;
                    }
                },
                '+' => {
                    if (sel) {
                        try w.print("{s}\n", .{line});
                        new_count += 1;
                        changed = true;
                    }
                    // Unselected additions are dropped.
                },
                '\\' => return error.NoNewlineHunk,
                else => try w.print("{s}\n", .{line}),
            }
        }

        if (!changed) continue;
        any_change = true;
        const body_bytes = try body.toOwnedSlice();
        defer allocator.free(body_bytes);
        try hunks_out.writer.print("@@ -{d},{d} +{d},{d} @@\n", .{ old_start, old_count, old_start, new_count });
        try hunks_out.writer.writeAll(body_bytes);
    }

    if (!any_change) return error.EmptySelection;
    const hunk_bytes = try hunks_out.toOwnedSlice();
    defer allocator.free(hunk_bytes);
    var patch: std.Io.Writer.Allocating = .init(allocator);
    errdefer patch.deinit();
    try patch.writer.writeAll(header);
    try patch.writer.writeAll(hunk_bytes);
    return patch.toOwnedSlice();
}

test "buildPartialFilePatch keeps only included lines across hunks" {
    const diff =
        "diff --git a/f b/f\n" ++ // 0
        "index 111..222 100644\n" ++ // 1
        "--- a/f\n" ++ // 2
        "+++ b/f\n" ++ // 3
        "@@ -1,3 +1,4 @@\n" ++ // 4  (hunk 0)
        " a\n" ++ // 5
        "+b\n" ++ // 6
        " c\n" ++ // 7
        " d\n" ++ // 8
        "@@ -10,2 +11,3 @@\n" ++ // 9  (hunk 1)
        " x\n" ++ // 10
        "+y\n" ++ // 11
        " z\n"; // 12
    var parsed = try parse(std.testing.allocator, diff);
    defer parsed.deinit(std.testing.allocator);

    // Include only the "+b" addition (line 6); the "+y" in hunk 1 is excluded,
    // so hunk 1 drops out entirely.
    var included: [13]bool = @splat(false);
    included[6] = true;
    const patch = try buildPartialFilePatch(std.testing.allocator, diff, parsed, &included);
    defer std.testing.allocator.free(patch);
    try std.testing.expectEqualStrings(
        "diff --git a/f b/f\nindex 111..222 100644\n--- a/f\n+++ b/f\n@@ -1,3 +1,4 @@\n a\n+b\n c\n d\n",
        patch,
    );

    // Including nothing yields EmptySelection.
    var none: [13]bool = @splat(false);
    try std.testing.expectError(error.EmptySelection, buildPartialFilePatch(std.testing.allocator, diff, parsed, &none));
}

test "buildPartialFilePatch turns an unselected deletion into context" {
    const diff =
        "diff --git a/f b/f\n" ++ // 0
        "index 111..222 100644\n" ++ // 1
        "--- a/f\n" ++ // 2
        "+++ b/f\n" ++ // 3
        "@@ -1,3 +1,2 @@\n" ++ // 4
        " a\n" ++ // 5
        "-b\n" ++ // 6
        "-c\n"; // 7
    var parsed = try parse(std.testing.allocator, diff);
    defer parsed.deinit(std.testing.allocator);

    // Include only the "-b" deletion; "-c" stays as context.
    var included: [8]bool = @splat(false);
    included[6] = true;
    const patch = try buildPartialFilePatch(std.testing.allocator, diff, parsed, &included);
    defer std.testing.allocator.free(patch);
    try std.testing.expectEqualStrings(
        "diff --git a/f b/f\nindex 111..222 100644\n--- a/f\n+++ b/f\n@@ -1,3 +1,2 @@\n a\n-b\n c\n",
        patch,
    );
}

test "parse splits header and hunks" {
    const diff =
        "diff --git a/f b/f\n" ++
        "index 111..222 100644\n" ++
        "--- a/f\n" ++
        "+++ b/f\n" ++
        "@@ -1,2 +1,3 @@\n" ++
        " a\n" ++
        "+b\n" ++
        " c\n" ++
        "@@ -10,2 +11,2 @@\n" ++
        "-x\n" ++
        "+y\n";
    var parsed = try parse(std.testing.allocator, diff);
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), parsed.hunks.len);
    try std.testing.expect(std.mem.startsWith(u8, diff[0..parsed.header_end], "diff --git"));
    try std.testing.expect(std.mem.startsWith(u8, diff[parsed.hunks[0].start..], "@@ -1,2 +1,3 @@"));
    try std.testing.expect(std.mem.startsWith(u8, diff[parsed.hunks[1].start..], "@@ -10,2 +11,2 @@"));
    try std.testing.expectEqual(@as(usize, 4), parsed.hunks[0].start_line);
    try std.testing.expectEqual(@as(usize, 8), parsed.hunks[1].start_line);
}

test "parse handles a diff with no hunks" {
    var parsed = try parse(std.testing.allocator, "");
    defer parsed.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), parsed.hunks.len);
    try std.testing.expectEqual(@as(usize, 0), parsed.header_end);
}

test "buildHunkPatch joins header with a single hunk" {
    const diff =
        "diff --git a/f b/f\n" ++
        "--- a/f\n" ++
        "+++ b/f\n" ++
        "@@ -1 +1,2 @@\n" ++
        " a\n" ++
        "+b\n" ++
        "@@ -5 +6,2 @@\n" ++
        " c\n" ++
        "+d\n";
    var parsed = try parse(std.testing.allocator, diff);
    defer parsed.deinit(std.testing.allocator);

    const patch = try buildHunkPatch(std.testing.allocator, diff, parsed, 1);
    defer std.testing.allocator.free(patch);

    try std.testing.expect(std.mem.startsWith(u8, patch, "diff --git a/f b/f\n"));
    try std.testing.expect(std.mem.indexOf(u8, patch, "@@ -5 +6,2 @@") != null);
    try std.testing.expect(std.mem.indexOf(u8, patch, "@@ -1 +1,2 @@") == null);
}

test "buildLinePatch keeps a selected addition and drops the rest" {
    // Matches the algorithm validated end-to-end against git apply: selecting
    // only the first added line drops the second and recomputes the counts.
    const diff =
        "diff --git a/f.txt b/f.txt\n" ++
        "index d68dd40..e5cc6e6 100644\n" ++
        "--- a/f.txt\n" ++
        "+++ b/f.txt\n" ++
        "@@ -1,4 +1,6 @@\n" ++
        " a\n" ++
        "+X\n" ++
        "+Y\n" ++
        " b\n" ++
        " c\n" ++
        " d\n";
    var parsed = try parse(std.testing.allocator, diff);
    defer parsed.deinit(std.testing.allocator);

    // Body line 1 is "+X" (0-based: " a"=0, "+X"=1, "+Y"=2, ...). Select only it.
    const patch = try buildLinePatch(std.testing.allocator, diff, parsed, 0, 1, 1, false);
    defer std.testing.allocator.free(patch);

    const expected =
        "diff --git a/f.txt b/f.txt\n" ++
        "index d68dd40..e5cc6e6 100644\n" ++
        "--- a/f.txt\n" ++
        "+++ b/f.txt\n" ++
        "@@ -1,4 +1,5 @@\n" ++
        " a\n" ++
        "+X\n" ++
        " b\n" ++
        " c\n" ++
        " d\n";
    try std.testing.expectEqualStrings(expected, patch);
}

test "buildNewFileDiscardPatch rewrites a new-file diff as a forward deletion" {
    // Discarding a line from a staged new file must not reverse a `new file mode`
    // patch (git: "new file ... depends on old contents"). Instead the current
    // lines form the old side and the discarded line becomes a deletion.
    const diff =
        "diff --git a/f.txt b/f.txt\n" ++
        "new file mode 100644\n" ++
        "index 0000000..d68dd40\n" ++
        "--- /dev/null\n" ++
        "+++ b/f.txt\n" ++
        "@@ -0,0 +1,4 @@\n" ++
        "+a\n" ++
        "+b\n" ++
        "+c\n" ++
        "+d\n";
    var parsed = try parse(std.testing.allocator, diff);
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expect(isNewFileDiff(diff, parsed));

    // Body index 1 is "+b"; discard just it.
    const patch = try buildNewFileDiscardPatch(std.testing.allocator, diff, parsed, 0, 1, 1);
    defer std.testing.allocator.free(patch);

    const expected =
        "diff --git a/f.txt b/f.txt\n" ++
        "--- a/f.txt\n" ++
        "+++ b/f.txt\n" ++
        "@@ -1,4 +1,3 @@\n" ++
        " a\n" ++
        "-b\n" ++
        " c\n" ++
        " d\n";
    try std.testing.expectEqualStrings(expected, patch);
}

test "buildLinePatch turns an unselected deletion into context" {
    const diff =
        "diff --git a/f b/f\n" ++
        "--- a/f\n" ++
        "+++ b/f\n" ++
        "@@ -1,3 +1,1 @@\n" ++
        "-a\n" ++
        "-b\n" ++
        " c\n";
    var parsed = try parse(std.testing.allocator, diff);
    defer parsed.deinit(std.testing.allocator);

    // Select only "-a" (body index 0); "-b" must become context " b".
    const patch = try buildLinePatch(std.testing.allocator, diff, parsed, 0, 0, 0, false);
    defer std.testing.allocator.free(patch);

    const expected =
        "diff --git a/f b/f\n" ++
        "--- a/f\n" ++
        "+++ b/f\n" ++
        "@@ -1,3 +1,2 @@\n" ++
        "-a\n" ++
        " b\n" ++
        " c\n";
    try std.testing.expectEqualStrings(expected, patch);
}

test "buildLinePatch reverse (unstage) keeps unselected additions as context" {
    // Staged diff with two additions; unstaging only the first must keep the
    // second as context (it is still in the index) — the mirror of staging,
    // which would drop it.
    const diff =
        "diff --git a/f.txt b/f.txt\n" ++
        "index d68dd40..e5cc6e6 100644\n" ++
        "--- a/f.txt\n" ++
        "+++ b/f.txt\n" ++
        "@@ -1,4 +1,6 @@\n" ++
        " a\n" ++
        "+X\n" ++
        "+Y\n" ++
        " b\n" ++
        " c\n" ++
        " d\n";
    var parsed = try parse(std.testing.allocator, diff);
    defer parsed.deinit(std.testing.allocator);

    const patch = try buildLinePatch(std.testing.allocator, diff, parsed, 0, 1, 1, true);
    defer std.testing.allocator.free(patch);

    const expected =
        "diff --git a/f.txt b/f.txt\n" ++
        "index d68dd40..e5cc6e6 100644\n" ++
        "--- a/f.txt\n" ++
        "+++ b/f.txt\n" ++
        "@@ -1,5 +1,6 @@\n" ++
        " a\n" ++
        "+X\n" ++
        " Y\n" ++
        " b\n" ++
        " c\n" ++
        " d\n";
    try std.testing.expectEqualStrings(expected, patch);
}

test "buildLinePatch reverse (unstage) drops unselected deletions" {
    // Staged diff with two deletions; unstaging only the first must drop the
    // second (it is absent from the index), the opposite of the staging case.
    const diff =
        "diff --git a/f b/f\n" ++
        "--- a/f\n" ++
        "+++ b/f\n" ++
        "@@ -1,3 +1,1 @@\n" ++
        "-a\n" ++
        "-b\n" ++
        " c\n";
    var parsed = try parse(std.testing.allocator, diff);
    defer parsed.deinit(std.testing.allocator);

    const patch = try buildLinePatch(std.testing.allocator, diff, parsed, 0, 0, 0, true);
    defer std.testing.allocator.free(patch);

    const expected =
        "diff --git a/f b/f\n" ++
        "--- a/f\n" ++
        "+++ b/f\n" ++
        "@@ -1,2 +1,1 @@\n" ++
        "-a\n" ++
        " c\n";
    try std.testing.expectEqualStrings(expected, patch);
}

test "buildLinePatch refuses a hunk with a no-newline marker" {
    const diff =
        "diff --git a/f b/f\n" ++
        "--- a/f\n" ++
        "+++ b/f\n" ++
        "@@ -1,2 +1,2 @@\n" ++
        " a\n" ++
        "-b\n" ++
        "\\ No newline at end of file\n" ++
        "+B\n" ++
        "\\ No newline at end of file\n";
    var parsed = try parse(std.testing.allocator, diff);
    defer parsed.deinit(std.testing.allocator);
    try std.testing.expectError(error.NoNewlineHunk, buildLinePatch(std.testing.allocator, diff, parsed, 0, 1, 1, false));
}

test "buildLinePatch rejects a selection with no change" {
    const diff =
        "diff --git a/f b/f\n" ++
        "--- a/f\n" ++
        "+++ b/f\n" ++
        "@@ -1,2 +1,2 @@\n" ++
        " a\n" ++
        "+b\n";
    var parsed = try parse(std.testing.allocator, diff);
    defer parsed.deinit(std.testing.allocator);
    // Body index 0 is the context " a"; selecting only it yields no change.
    try std.testing.expectError(error.EmptySelection, buildLinePatch(std.testing.allocator, diff, parsed, 0, 0, 0, false));
}

test "newFileLineAt maps diff lines to new-file lines" {
    const d =
        "diff --git a/f b/f\n" ++ // 0
        "--- a/f\n" ++ // 1
        "+++ b/f\n" ++ // 2
        "@@ -10,4 +10,4 @@ fn x\n" ++ // 3
        " ctx\n" ++ // 4 -> 10
        "-old\n" ++ // 5 -> 11
        "+new\n" ++ // 6 -> 11
        " ctx\n" ++ // 7 -> 12
        "@@ -30,2 +30,3 @@\n" ++ // 8
        " ctx\n" ++ // 9 -> 30
        "+add\n"; // 10 -> 31
    try std.testing.expectEqual(@as(?usize, 10), newFileLineAt(d, 4));
    try std.testing.expectEqual(@as(?usize, 11), newFileLineAt(d, 5));
    try std.testing.expectEqual(@as(?usize, 11), newFileLineAt(d, 6));
    try std.testing.expectEqual(@as(?usize, 12), newFileLineAt(d, 7));
    try std.testing.expectEqual(@as(?usize, 31), newFileLineAt(d, 10));
    // Header and hunk-header lines land on the next change.
    try std.testing.expectEqual(@as(?usize, 11), newFileLineAt(d, 0));
    try std.testing.expectEqual(@as(?usize, 31), newFileLineAt(d, 8));
    try std.testing.expectEqual(@as(?usize, null), newFileLineAt(d, 99));
    try std.testing.expectEqual(@as(?usize, null), newFileLineAt("not a diff\n", 0));
    // A deleted file's only hunk starts at +0: clamp to line 1.
    try std.testing.expectEqual(@as(?usize, 1), newFileLineAt("@@ -1,1 +0,0 @@\n-gone\n", 1));
    // Combined diff: two prefix columns.
    const c = "@@@ -1,2 -1,2 +5,3 @@@\n  ctx\n- gone\n++both\n";
    try std.testing.expectEqual(@as(?usize, 6), newFileLineAt(c, 2));
    try std.testing.expectEqual(@as(?usize, 6), newFileLineAt(c, 3));
}

test "selection helpers for a new file's hunk" {
    const a = std.testing.allocator;
    const diff =
        \\diff --git a/n.txt b/n.txt
        \\new file mode 100755
        \\--- /dev/null
        \\+++ b/n.txt
        \\@@ -0,0 +1,3 @@
        \\+one
        \\+two
        \\+last
        \\\ No newline at end of file
        \\
    ;
    var parsed = try parse(a, diff);
    defer parsed.deinit(a);
    try std.testing.expect(selectionCoversAllChanges(diff, parsed, 0, 0, 2));
    try std.testing.expect(selectionCoversAllChanges(diff, parsed, 0, 0, 3)); // the marker line too
    try std.testing.expect(!selectionCoversAllChanges(diff, parsed, 0, 1, 2));

    const first_two = try selectedAddedContent(a, diff, parsed, 0, 0, 1);
    defer a.free(first_two);
    try std.testing.expectEqualStrings("one\ntwo\n", first_two);
    // The last line keeps having no newline.
    const last = try selectedAddedContent(a, diff, parsed, 0, 2, 2);
    defer a.free(last);
    try std.testing.expectEqualStrings("last", last);
    try std.testing.expectError(error.EmptySelection, selectedAddedContent(a, diff, parsed, 0, 3, 3));

    // The creation patch keeps the mode, drops the whole-file index line, and
    // carries the no-newline marker only after the real last line.
    const mid = try buildNewFilePartialPatch(a, diff, parsed, 0, 1, 1);
    defer a.free(mid);
    try std.testing.expectEqualStrings(
        \\diff --git a/n.txt b/n.txt
        \\new file mode 100755
        \\--- /dev/null
        \\+++ b/n.txt
        \\@@ -0,0 +1,1 @@
        \\+two
        \\
    , mid);
    const tail = try buildNewFilePartialPatch(a, diff, parsed, 0, 1, 2);
    defer a.free(tail);
    try std.testing.expect(std.mem.endsWith(u8, tail, "@@ -0,0 +1,2 @@\n+two\n+last\n\\ No newline at end of file\n"));
}
