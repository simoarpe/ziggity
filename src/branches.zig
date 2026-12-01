//! Branch-panel management actions, dispatched by tab (Local / Remotes / Tags /
//! Worktrees / Submodules): create, checkout, delete (menu + per-tab targets),
//! fast-forward, set-upstream, and editing/removing remotes. Free functions over
//! `*App`; they route through the shared confirmation/mutation machinery.
const std = @import("std");

const app_mod = @import("app.zig");
const git_mod = @import("git.zig");
const model = @import("model.zig");
const textmatch = @import("textmatch.zig");

const App = app_mod.App;

pub fn startNewForBranchTab(self: *App) !void {
    if (self.branches_tab == .tags) {
        self.tag_target_len = 0; // tag HEAD
        return self.startTextPrompt(.new_tag);
    }
    if (self.branches_tab == .remotes) return self.startTextPrompt(.add_remote_name);
    return self.startTextPrompt(.new_branch);
}

/// `e` on the remotes list: rename the remote (enter to keep) then edit its URL.
pub fn startEditRemote(self: *App) !void {
    const remote = self.selectedRemote() orelse {
        try self.setMessage("no remote selected", .{});
        return;
    };
    const n = @min(remote.name.len, self.remote_name_buf.len);
    @memcpy(self.remote_name_buf[0..n], remote.name[0..n]);
    self.remote_name_len = n;
    self.mode = .text_prompt;
    self.text_prompt_kind = .rename_remote;
    self.focus = .branches;
    self.input_buffer.clearRetainingCapacity();
    try self.input_buffer.appendSlice(self.allocator, remote.name);
    self.prompt_cursor = self.input_buffer.items.len;
    self.prompt_scroll = 0;
    try self.setMessage("rename remote {s} (enter to keep)", .{remote.name});
}

pub fn startRemoveRemote(self: *App) !void {
    const remote = self.selectedRemote() orelse {
        try self.setMessage("no remote selected", .{});
        return;
    };
    const n = @min(remote.name.len, self.remote_name_buf.len);
    @memcpy(self.remote_name_buf[0..n], remote.name[0..n]);
    self.remote_name_len = n;
    return self.requestConfirmation(.remove_remote, "confirm remove remote {s}", .{remote.name});
}

/// `F` on a local branch: force-checkout it, discarding uncommitted changes.
pub fn forceCheckoutSelectedBranch(self: *App) !void {
    const branch = self.selectedBranch() orelse {
        try self.setMessage("no branch selected", .{});
        return;
    };
    if (branch.current) {
        try self.setMessage("already on {s}", .{branch.name});
        return;
    }
    return self.requestConfirmation(.force_checkout, "force checkout {s}? (discards changes)", .{branch.name});
}

pub fn setUpstreamToSelected(self: *App) !void {
    if (self.branches_tab != .remotes) {
        try self.setMessage("select a remote branch (Remotes tab) to track", .{});
        return;
    }
    const branch = self.selectedRemoteBranch() orelse {
        try self.setMessage("no remote branch selected", .{});
        return;
    };
    try self.beginOpFmt("git branch --set-upstream-to={s}", .{branch.name});
    return self.runMutationScoped(try self.git.setUpstream(branch.name), App.Refresh.upstream, "tracking {s}", .{branch.name});
}

/// `d` in the Branches panel deletes by tab: local branch / tag / remote.
pub fn startDeleteForBranchTab(self: *App) !void {
    switch (self.branches_tab) {
        .local => return startBranchDelete(self),
        .tags => return self.startTagDeleteMenu(),
        .remotes => {
            const branch = self.selectedRemoteBranch() orelse {
                try self.setMessage("no remote branch selected", .{});
                return;
            };
            return self.requestConfirmation(.delete_remote_branch, "confirm delete remote {s}", .{branch.name});
        },
    }
}

/// `d` on the Local tab: delete the selected branch, or every branch in the
/// range selection. One action works out what the branch needs, so the user
/// does not have to know up front what git will accept:
///   - a branch that another worktree has checked out opens a menu to remove
///     or detach that worktree first, since git deletes it only after that;
///   - a branch whose commits are all on HEAD, its upstream, or a main branch
///     asks with the plain prompt: only the branch itself goes;
///   - any other branch asks with the "not fully merged" prompt, since
///     deleting it loses commits.
/// Every delete asks, unless its prompt is turned off (see
/// `confirmBranchDelete`). What `d` acts on is captured here, so the steps in
/// between (the menu, the prompt) cannot end up deleting something other than
/// what they described.
pub fn startBranchDelete(self: *App) !void {
    const selected = try localBranchForAction(self) orelse return;

    // Borrowed from `data.branches`; copied into the captured target below.
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(self.allocator);
    const ranged = self.rangeActive() and self.focus == .branches and !self.branchFilesActive() and !self.branch_commits_active;
    if (ranged) {
        // Range bounds are visible ordinals; map each to its raw branch (the
        // filter may hide some). The checked-out branch cannot be deleted, so
        // it is left out and the rest of the selection still goes through.
        const bnd = self.rangeBounds().?;
        var ord = bnd.lo;
        while (ord <= bnd.hi) : (ord += 1) {
            const raw = self.rawBranchIndex(ord) orelse continue;
            if (self.data.branches[raw].current) continue;
            try names.append(self.allocator, self.data.branches[raw].name);
        }
        if (names.items.len == 0) {
            try self.setMessage("no deletable branch in selection", .{});
            return;
        }
    } else {
        if (selected.current) {
            try self.setMessage("cannot delete the checked-out branch", .{});
            return;
        }
        try names.append(self.allocator, selected.name);
    }

    // Read the worktrees now rather than trust the loaded list: this decides
    // what the delete does. If they cannot be read, carry on as if there were
    // none, and git's own refusal is the fallback.
    const worktrees = self.git.loadWorktrees() catch try self.allocator.alloc(model.Worktree, 0);
    defer {
        for (worktrees) |*wt| wt.deinit(self.allocator);
        self.allocator.free(worktrees);
    }
    var holder: ?[]const u8 = null;
    for (names.items) |name| {
        if (holdingWorktree(worktrees, name)) |path| {
            holder = path;
            break;
        }
    }
    if (holder != null and names.items.len > 1) {
        try self.setMessage("some selected branches are checked out in other worktrees: delete those one at a time", .{});
        return;
    }

    self.setConfirmTarget(.{ .delete_branches = try captureBranches(self.allocator, names.items, ranged, holder) });
    if (holder) |path| {
        // The branch goes in the title and the worktree's path on the line
        // under it, which keeps the tail of a path too long to fit. Both are
        // copied into the menu's App-owned buffer, one half each, so they
        // outlive the lists they came from.
        const title_buf = self.menu_subtitle_buf[0..300];
        const path_buf = self.menu_subtitle_buf[300..];
        const title = std.fmt.bufPrint(title_buf, "{s} is checked out in a worktree", .{names.items[0]}) catch "Branch checked out in a worktree";
        const shown = path[path.len -| path_buf.len..];
        @memcpy(path_buf[0..shown.len], shown);
        self.mode = .menu;
        self.active_menu = .{
            .title = title,
            .items = &app_mod.held_branch_menu,
            .index = 0,
            .subtitle = path_buf[0..shown.len],
        };
        try self.setMessage("{s} is checked out in another worktree", .{names.items[0]});
        return;
    }
    return confirmBranchDelete(self);
}

/// The path of the other worktree that has branch `name` checked out, if any.
fn holdingWorktree(worktrees: []const model.Worktree, name: []const u8) ?[]const u8 {
    for (worktrees) |wt| {
        if (!wt.is_current and std.mem.eql(u8, wt.branch, name)) return wt.path;
    }
    return null;
}

fn captureBranches(allocator: std.mem.Allocator, names: []const []const u8, from_range: bool, worktree: ?[]const u8) !app_mod.ConfirmTarget.DeleteBranches {
    var copies: std.ArrayList([]u8) = .empty;
    errdefer {
        for (copies.items) |c| allocator.free(c);
        copies.deinit(allocator);
    }
    for (names) |name| {
        const copy = try allocator.dupe(u8, name);
        errdefer allocator.free(copy);
        try copies.append(allocator, copy);
    }
    const worktree_copy: ?[]u8 = if (worktree) |w| try allocator.dupe(u8, w) else null;
    errdefer if (worktree_copy) |w| allocator.free(w);
    return .{ .names = try copies.toOwnedSlice(allocator), .from_range = from_range, .worktree = worktree_copy };
}

/// A worktree menu item was chosen: note how to free the branch, then ask
/// the same way as for any other delete.
pub fn deleteHeldBranch(self: *App, release: git_mod.Git.WorktreeRelease) !void {
    switch (self.confirm_target) {
        .delete_branches => |*d| d.release = release,
        else => return,
    }
    return confirmBranchDelete(self);
}

/// Ask before deleting the captured branches. Which prompt depends on what is
/// at stake: `delete_fully_merged_branch` when every commit is also found
/// elsewhere, and `delete_branch` when deleting loses commits. They are worded
/// and titled differently. `skip_confirm.delete_fully_merged_branch` turns off
/// the first alone, and `skip_confirm.delete_branch` turns off both.
fn confirmBranchDelete(self: *App) !void {
    const names = switch (self.confirm_target) {
        .delete_branches => |d| d.names,
        else => return,
    };
    if (try allMerged(self, names)) {
        if (names.len == 1) return self.requestConfirmation(.delete_fully_merged_branch, "confirm delete {s}", .{names[0]});
        return self.requestConfirmation(.delete_fully_merged_branch, "confirm delete of {d} branches", .{names.len});
    }
    if (names.len == 1) return self.requestConfirmation(.delete_branch, "{s} is not fully merged: delete it anyway?", .{names[0]});
    return self.requestConfirmation(.delete_branch, "some of the {d} selected branches are not fully merged: delete them anyway?", .{names.len});
}

fn allMerged(self: *App, names: []const []u8) !bool {
    const mains = try self.git.mainBranchRefs();
    defer git_mod.freeRefList(self.allocator, mains);
    for (names) |name| {
        // Compare against the upstream only while its tracking ref exists.
        const has_upstream = for (self.data.branches) |b| {
            if (std.mem.eql(u8, b.name, name)) break b.upstream != null and !b.upstream_gone;
        } else false;
        if (!try self.git.branchIsMerged(name, has_upstream, mains)) return false;
    }
    return true;
}

/// Delete the captured branches: the last step of `d`, reached once the
/// prompt is confirmed (or skipped by its flag).
pub fn deleteCapturedBranches(self: *App) !void {
    var target = self.takeConfirmTarget();
    defer target.deinit(self.allocator);
    const d = switch (target) {
        .delete_branches => |d| d,
        else => return,
    };
    if (d.names.len == 0) return;
    if (d.from_range) self.clearRange();
    if (d.worktree) |path| return requestHeldBranchDelete(self, d.names[0], path, d.release);
    if (d.names.len == 1) {
        const name = d.names[0];
        var cmd_buf: [320]u8 = undefined;
        const cmd = std.fmt.bufPrint(&cmd_buf, "git branch -D -- {s}", .{name}) catch "git branch -D";
        // `echo`: the status line shows git's own line, which names the old tip.
        return self.requestMutation(.{ .delete_branch = name }, .{ .gerund = "deleting", .command = cmd, .echo = true, .refresh = App.Refresh.branches }, "deleted {s}", .{name});
    }
    const res = try self.git.deleteBranches(d.names);
    self.recordDeletedBranches(res.stdout);
    return self.runMutationScoped(res, App.Refresh.branches, "deleted {d} branches", .{d.names.len});
}

/// Queue "make the worktree let go of the branch, then delete the branch".
pub fn requestHeldBranchDelete(self: *App, name: []const u8, worktree: []const u8, release: git_mod.Git.WorktreeRelease) !void {
    var cmd_buf: [1400]u8 = undefined;
    const cmd = switch (release) {
        .remove => std.fmt.bufPrint(&cmd_buf, "git worktree remove -- {s} && git branch -D -- {s}", .{ worktree, name }),
        .force_remove => std.fmt.bufPrint(&cmd_buf, "git worktree remove --force -- {s} && git branch -D -- {s}", .{ worktree, name }),
        .detach => std.fmt.bufPrint(&cmd_buf, "git -C {s} checkout --detach && git branch -D -- {s}", .{ worktree, name }),
    } catch "git branch -D";
    return self.requestMutation(.{ .delete_held_branch = .{ .name = name, .worktree = worktree, .release = release } }, .{ .gerund = "deleting", .command = cmd, .echo = true, .refresh = App.Refresh.worktree_add }, "deleted {s}", .{name});
}

pub fn startBranchConfirm(self: *App, kind: app_mod.Confirmation) !void {
    const branch = try localBranchForAction(self) orelse return;
    if (branch.current) {
        try self.setMessage("select a branch other than the current one", .{});
        return;
    }
    return self.requestConfirmation(kind, "confirm action on {s}", .{branch.name});
}

pub fn fastForwardSelectedBranch(self: *App) !void {
    const branch = try localBranchForAction(self) orelse return;
    const upstream = branch.upstream orelse {
        try self.setMessage("{s} has no upstream to fast-forward", .{branch.name});
        return;
    };
    if (branch.current) {
        var cmd_buf: [160]u8 = undefined;
        const cmd = std.fmt.bufPrint(&cmd_buf, "git merge --ff-only {s}", .{upstream}) catch "git merge --ff-only";
        return self.requestMutation(.fast_forward_current, .{ .gerund = "fast-forwarding", .command = cmd }, "fast-forwarded {s}", .{branch.name});
    }
    const slash = std.mem.indexOfScalar(u8, upstream, '/') orelse {
        try self.setMessage("cannot parse upstream {s}", .{upstream});
        return;
    };
    const remote = upstream[0..slash];
    const remote_ref = upstream[slash + 1 ..];
    var cmd_buf: [192]u8 = undefined;
    const cmd = std.fmt.bufPrint(&cmd_buf, "git fetch {s} {s}:{s}", .{ remote, remote_ref, branch.name }) catch "git fetch";
    return self.requestMutation(.{ .fast_forward_branch = .{ .remote = remote, .remote_ref = remote_ref, .local = branch.name } }, .{ .gerund = "fast-forwarding", .command = cmd }, "fast-forwarded {s}", .{branch.name});
}

/// Validate that a branch action can run: the Branches panel must be on the
/// Local tab with a branch selected. Returns the selected branch or null
/// (after setting an explanatory message).
pub fn localBranchForAction(self: *App) !?model.Branch {
    if (self.branches_tab != .local) {
        try self.setMessage("branch actions apply to the Local tab", .{});
        return null;
    }
    return self.selectedBranch() orelse {
        try self.setMessage("no branch selected", .{});
        return null;
    };
}

pub fn checkoutSelectedBranch(self: *App) !void {
    switch (self.branches_tab) {
        .local => {
            const branch = self.selectedBranch() orelse {
                try self.setMessage("no branch selected", .{});
                return;
            };
            if (branch.current) {
                try self.setMessage("already on {s}", .{branch.name});
                return;
            }
            return self.requestMutation(.{ .checkout = branch.name }, .{ .gerund = "checking out", .command = "git checkout", .refresh = App.Refresh.checkout }, "checked out {s}", .{branch.name});
        },
        .remotes => {
            const branch = self.selectedRemoteBranch() orelse {
                try self.setMessage("no remote branch selected", .{});
                return;
            };
            // git's DWIM checkout creates a local tracking branch from
            // "<remote>/<name>" when "<name>" doesn't already exist locally.
            const local_name = textmatch.localNameForRemote(branch.name);
            return self.requestMutation(.{ .checkout = local_name }, .{ .gerund = "checking out", .command = "git checkout", .refresh = App.Refresh.checkout }, "checked out {s}", .{local_name});
        },
        .tags => {
            const tag = self.selectedTag() orelse {
                try self.setMessage("no tag selected", .{});
                return;
            };
            return self.requestMutation(.{ .checkout = tag.name }, .{ .gerund = "checking out", .command = "git checkout", .refresh = App.Refresh.checkout }, "checked out {s} (detached)", .{tag.name});
        },
    }
}
