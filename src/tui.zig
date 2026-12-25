const std = @import("std");
const vaxis = @import("vaxis");

const app_mod = @import("app.zig");
const config_mod = @import("config.zig");
const credentials_mod = @import("credentials.zig");
const git_mod = @import("git.zig");
const filetree = @import("filetree.zig");
const model = @import("model.zig");
const textmatch = @import("textmatch.zig");
const patch_mod = @import("patch.zig");
const conflicts_mod = @import("conflicts.zig");
const diffmode_mod = @import("diffmode.zig");
const donut_mod = @import("donut.zig");
const rebaseplan_mod = @import("rebaseplan.zig");
const staging_mod = @import("staging.zig");
const commitgraph_mod = @import("commitgraph.zig");
const graphlanes_mod = @import("graphlanes.zig");
const aiauthor_mod = @import("aiauthor.zig");
const worddiff = @import("worddiff.zig");
const sidebyside = @import("sidebyside.zig");
const updatecheck_mod = @import("updatecheck.zig");

/// Active theme, set from config at startup and read by `styles()`.
var ui_theme: config_mod.Theme = .{};

/// Whether to emphasize the changed words within a `-`/`+` line pair (delta
/// style). Set from config at startup; toggle off for plain line-level diffs.
var word_diff_enabled: bool = true;

/// Scratch for the Diff panel title with the soft-wrap indicator appended, so
/// the current wrap state is always visible in the header (not just a transient
/// message). Module-level so the title outlives the frame flush.
var main_title_wrap_buf: [128]u8 = undefined;
var split_title_buf: [64]u8 = undefined;
var review_footer_buf: [256]u8 = undefined;

/// Append the wrap indicator to a Diff-panel title when wrapping is on, so the
/// current wrap state is visible in the header rather than only in a message.
fn titleWithWrap(app: *const app_mod.App, title: []const u8, buf: []u8) []const u8 {
    if (!app.wrap_diff) return title;
    return std.fmt.bufPrint(buf, "{s}  \u{21A9} wrap", .{title}) catch title;
}

const Event = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    focus_in,
    focus_out,
    paste_start,
    paste_end,
    refresh_tick,
    spinner_tick,
    anim_tick,
    fetch_tick,
    external_check_tick,
    external_check_done,
    bg_fetch_done,
    update_check_done,
    commit_graph_done,
    command_done,
    preview_done,
    worktree_done,
    mutation_done,
    repo_load_done,
    scoped_load_done,
    graph_done,
    pr_status_done,
    ai_title_done,
    ai_desc_done,
    pr_gen_done,
};

/// A network op run off the UI loop. Allocations use the SMP allocator, which is
/// thread-safe, so a worker thread and the UI thread can share it with no
/// cross-thread allocator race.
///
/// It must not be the page allocator. The startup fan-out makes a few thousand
/// tiny allocations (per commit: a hash, an author, a subject, and so on), and
/// the page allocator rounds each one up to a whole page, 16 KiB on Apple
/// silicon. On this repository that is 3098 allocations holding about 300 KB of
/// strings, which the page allocator would inflate to roughly 48 MB of resident
/// memory for as long as the load is in flight, against the 8 MB the process
/// uses in total.
const async_allocator = std.heap.smp_allocator;

const AsyncJob = struct {
    io: std.Io,
    loop: *vaxis.Loop(Event),
    root: []const u8,
    environ: *std.process.Environ.Map,
    /// When credentials have been entered, an owned clone of `environ` carrying
    /// the askpass wiring + secrets. Used in place of `environ` for this op and
    /// freed when the op finishes; null otherwise.
    cred_environ: ?std.process.Environ.Map = null,
    op: app_mod.AsyncOp,
    /// For `push_set_upstream`/`push_tag`/`fetch_remote`: the remote and branch
    /// appended after the op's args (`push --set-upstream <remote> <branch>`).
    /// Owned copies (`async_allocator`), so the app is free to replace its own
    /// `push_upstream_*`/`fetch_remote_name` while the worker runs. Freed by
    /// `freeTargets` once the future has been awaited.
    upstream_remote: ?[]const u8 = null,
    upstream_branch: ?[]const u8 = null,
    /// For fetch ops: the `--prune`/`--no-prune` flag forced by `fetch_prune_mode`,
    /// or null to defer to the user's `fetch.prune` config. A static string (no
    /// allocation), appended to the fetch argv by the worker.
    fetch_prune_arg: ?[]const u8 = null,
    result: ?git_mod.ExecResult = null,

    fn freeTargets(self: *AsyncJob) void {
        if (self.upstream_remote) |r| async_allocator.free(r);
        if (self.upstream_branch) |b| async_allocator.free(b);
        self.upstream_remote = null;
        self.upstream_branch = null;
    }
};

fn asyncWorker(job: *AsyncJob) void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(async_allocator);
    argv.append(async_allocator, "git") catch return postDone(job);
    argv.appendSlice(async_allocator, job.op.argv()) catch return postDone(job);
    // A fetch forced on/off by `fetch_prune_mode` appends `--prune`/`--no-prune`
    // (before any remote name, so `git fetch --prune <remote>` stays valid).
    if (job.fetch_prune_arg) |p| argv.append(async_allocator, p) catch return postDone(job);
    // A first push of an upstream-less branch appends "<remote> <branch>".
    if (job.upstream_remote) |r| argv.append(async_allocator, r) catch return postDone(job);
    if (job.upstream_branch) |b| argv.append(async_allocator, b) catch return postDone(job);

    // Use the credential-bearing clone when present, else the shared environment
    // (which sets GIT_TERMINAL_PROMPT=0 so git never blocks on a terminal
    // prompt). The credential clone points GIT_ASKPASS back at this binary, so
    // git fetches the entered username/password from us instead.
    const base_env = if (job.cred_environ) |*e| e else job.environ;
    // A pull that ends up rebasing (e.g. the user has `pull.rebase = interactive`
    // configured) must never try to open an editor: ziggity owns the terminal and
    // this runs off the UI thread, so an editor would hang or corrupt the screen.
    // Force the rebase-todo and commit-message editors to the shell no-op (`:`),
    // so the rebase proceeds unattended. Only for pull ops.
    var pull_env: std.process.Environ.Map = undefined;
    var have_pull_env = false;
    if (job.op.isPull()) {
        if (base_env.clone(async_allocator)) |cloned| {
            pull_env = cloned;
            pull_env.put("GIT_SEQUENCE_EDITOR", ":") catch {};
            pull_env.put("GIT_EDITOR", ":") catch {};
            have_pull_env = true;
        } else |_| {}
    }
    defer if (have_pull_env) pull_env.deinit();
    const env = if (have_pull_env) &pull_env else base_env;
    const result = git_mod.runWithLockRetry(async_allocator, job.io, .{
        .argv = argv.items,
        .cwd = .{ .path = job.root },
        .environ_map = env,
        .stdout_limit = .limited(16 * 1024 * 1024),
        .stderr_limit = .limited(4 * 1024 * 1024),
    }) catch {
        if (job.cred_environ) |*e| {
            e.deinit();
            job.cred_environ = null;
        }
        return postDone(job);
    };

    if (job.cred_environ) |*e| {
        e.deinit();
        job.cred_environ = null;
    }
    job.result = .{ .stdout = result.stdout, .stderr = result.stderr, .term = result.term };
    postDone(job);
}

fn postDone(job: *AsyncJob) void {
    _ = job.loop.tryPostEvent(.command_done) catch false;
}

/// A preview diff generated off the UI loop. Runs the queued `PreviewJob`'s git
/// commands with the page allocator (thread-safe, independent of the gpa) and
/// posts `.preview_done` so the loop can hand the result back to the app.
const PreviewRun = struct {
    io: std.Io,
    loop: *vaxis.Loop(Event),
    root: []const u8,
    job: app_mod.PreviewJob,
    result: ?[]u8 = null,
};

fn previewWorker(pr: *PreviewRun) void {
    pr.result = pr.job.run(async_allocator, pr.io, pr.root) catch null;
    _ = pr.loop.tryPostEvent(.preview_done) catch false;
}

/// The background working-tree refresh (the 1.5s tick). Gathers `git status`
/// and friends off the UI loop with the page allocator and posts
/// `.worktree_done` so the loop can apply the snapshot on the UI thread.
const WorktreeRun = struct {
    io: std.Io,
    loop: *vaxis.Loop(Event),
    root: []u8,
    git_dir: []const u8,
    environ: *std.process.Environ.Map,
    untracked: git_mod.Git.UntrackedFiles = .all,
    generation: u64,
    result: ?app_mod.WorktreeSnapshot = null,
};

fn worktreeWorker(wr: *WorktreeRun) void {
    wr.result = app_mod.WorktreeSnapshot.load(async_allocator, wr.io, wr.environ, wr.root, wr.git_dir, wr.untracked) catch null;
    _ = wr.loop.tryPostEvent(.worktree_done) catch false;
}

/// The cheap external-change poll (config `external_change_interval_secs`).
/// Hashes all refs off the UI loop with a throwaway Git bound to the page
/// allocator — a read-only `git show-ref`, so no command log and nothing to
/// deinit — and posts `.external_check_done`. `result` is null when the git call
/// could not run (treated as "unchanged" by the apply step).
const ExternalCheckRun = struct {
    io: std.Io,
    loop: *vaxis.Loop(Event),
    root: []u8,
    git_dir: []const u8,
    environ: *std.process.Environ.Map,
    result: ?u64 = null,
};

fn externalCheckWorker(er: *ExternalCheckRun) void {
    var wgit = git_mod.Git{
        .allocator = async_allocator,
        .io = er.io,
        .environ = er.environ,
        .root = er.root,
        .git_dir = @constCast(er.git_dir),
    };
    er.result = wgit.refsFingerprint();
    _ = er.loop.tryPostEvent(.external_check_done) catch false;
}

/// The commit-graph viewer's `git log --graph` load, run off the UI loop so a
/// big repo's graph doesn't block navigation. Posts `.graph_done`.
const GraphRun = struct {
    io: std.Io,
    loop: *vaxis.Loop(Event),
    root: []const u8,
    environ: *std.process.Environ.Map,
    all: bool,
    // When not `all` but the current branch tracks an upstream, include it so the
    // default graph shows the commits to pull (the remote's lane) alongside HEAD.
    include_upstream: bool,
    // Commit ordering, kept in step with the Commits panel so the graph agrees on
    // chronology. `--graph` implies topo-order, so date order must be requested.
    log_order: model.LogOrder,
    generation: u64,
    result: ?[]u8 = null,
    parents: ?[]u8 = null,
};

/// Append the revision scope shared by both graph passes: `--all` for every
/// ref, else `HEAD @{upstream}` to show the current branch and its incoming
/// commits, else nothing (git defaults to HEAD when there is no upstream).
fn appendGraphScope(argv: *std.ArrayList([]const u8), gr: *GraphRun) !void {
    if (gr.all) {
        try argv.append(async_allocator, "--all");
    } else if (gr.include_upstream) {
        try argv.appendSlice(async_allocator, &.{ "HEAD", "@{upstream}" });
    }
}

fn graphWorker(gr: *GraphRun) void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(async_allocator);
    // Rich one-line-per-commit format: hash, decorations, author, relative date,
    // then subject — colourised by git so printAnsi renders it directly.
    // Branch/tag names (%d) get a fixed bold magenta so they stand out rather
    // than relying on git's theme-dependent auto decoration colours. The author
    // name is wrapped in 0x1f sentinels (not coloured by git) so `recolorGraphAuthors`
    // can paint each author in its own palette colour, matching the Commits panel.
    const base = [_][]const u8{ "git", "--no-optional-locks", "log", "--graph", "--color=always", "--decorate", "-n", "5000", "--format=format:%C(yellow)%h%C(bold magenta)%d%C(reset) %x1f%an%x1f %C(green)%ar%C(reset)  %s" };
    argv.appendSlice(async_allocator, &base) catch return postGraph(gr);
    // `--graph` orders topologically unless told otherwise; match the Commits panel.
    argv.append(async_allocator, model.graphOrderFlag(gr.log_order)) catch return postGraph(gr);
    appendGraphScope(&argv, gr) catch return postGraph(gr);
    const r = git_mod.runWithLockRetry(async_allocator, gr.io, .{
        .argv = argv.items,
        .cwd = .{ .path = gr.root },
        .environ_map = gr.environ,
        .stdout_limit = .limited(16 * 1024 * 1024),
        .stderr_limit = .limited(1 * 1024 * 1024),
    }) catch return postGraph(gr);
    gr.result = r.stdout; // owned by async_allocator; freed in completeGraph
    async_allocator.free(r.stderr);

    // Second, scope-matched pass: one `%h %p` line per commit (no graph, no
    // colour) so the viewer can resolve first-parents. Best-effort — if it
    // fails, parent-jump is simply unavailable this load.
    var pargv: std.ArrayList([]const u8) = .empty;
    defer pargv.deinit(async_allocator);
    const pbase = [_][]const u8{ "git", "--no-optional-locks", "log", "-n", "5000", "--format=%h %p" };
    pargv.appendSlice(async_allocator, &pbase) catch return postGraph(gr);
    pargv.append(async_allocator, model.graphOrderFlag(gr.log_order)) catch return postGraph(gr);
    appendGraphScope(&pargv, gr) catch return postGraph(gr);
    if (git_mod.runWithLockRetry(async_allocator, gr.io, .{
        .argv = pargv.items,
        .cwd = .{ .path = gr.root },
        .environ_map = gr.environ,
        .stdout_limit = .limited(16 * 1024 * 1024),
        .stderr_limit = .limited(1 * 1024 * 1024),
    })) |pr| {
        gr.parents = pr.stdout; // owned by async_allocator; freed in completeGraph
        async_allocator.free(pr.stderr);
    } else |_| {}

    postGraph(gr);
}

fn postGraph(gr: *GraphRun) void {
    _ = gr.loop.tryPostEvent(.graph_done) catch false;
}

/// A quiet periodic `git fetch` run off the UI loop (config `fetch_interval_secs`), so
/// the behind/ahead counts reflect new remote commits. The shared environment
/// has `GIT_TERMINAL_PROMPT=0` and no askpass, so it fails silently rather than
/// prompting when the remote needs credentials. Output is discarded; posts
/// `.bg_fetch_done` so the loop can refresh the branch/status views.
const BgFetchRun = struct {
    io: std.Io,
    loop: *vaxis.Loop(Event),
    root: []const u8,
    environ: *std.process.Environ.Map,
    /// The `--prune`/`--no-prune` flag forced by `fetch_prune_mode`, or null to
    /// defer to the user's `fetch.prune` config. Keeps the background auto-fetch
    /// consistent with the manual fetch (so a `= on` user prunes stale branches
    /// automatically over time). A static string, no allocation.
    prune_arg: ?[]const u8 = null,
};

fn bgFetchWorker(fr: *BgFetchRun) void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(async_allocator);
    argv.appendSlice(async_allocator, &.{ "git", "--no-optional-locks", "fetch", "--all", "--no-write-fetch-head" }) catch {
        _ = fr.loop.tryPostEvent(.bg_fetch_done) catch false;
        return;
    };
    if (fr.prune_arg) |p| argv.append(async_allocator, p) catch {};
    if (git_mod.runWithLockRetry(async_allocator, fr.io, .{
        .argv = argv.items,
        .cwd = .{ .path = fr.root },
        .environ_map = fr.environ,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    })) |r| {
        async_allocator.free(r.stdout);
        async_allocator.free(r.stderr);
    } else |_| {}
    _ = fr.loop.tryPostEvent(.bg_fetch_done) catch false;
}

/// The look for a newer ziggity release (config `update_check`), off the UI loop
/// because it waits on the network. It never touches the open repository, so
/// switching repositories leaves it running.
const UpdateCheckRun = struct {
    io: std.Io,
    loop: *vaxis.Loop(Event),
    environ: *std.process.Environ.Map,
    result: ?updatecheck_mod.Version = null,
};

fn updateCheckWorker(ur: *UpdateCheckRun) void {
    ur.result = updatecheck_mod.newestRelease(async_allocator, ur.io, ur.environ, updatecheck_mod.repo_url);
    _ = ur.loop.tryPostEvent(.update_check_done) catch false;
}

/// A background refresh of git's commit-graph cache (see `Git.ensureCommitGraph`),
/// run after the first paint so it never delays startup. Posts
/// `.commit_graph_done`.
const CommitGraphRun = struct {
    io: std.Io,
    loop: *vaxis.Loop(Event),
    root: []u8,
    git_dir: []const u8,
    environ: *std.process.Environ.Map,
};

fn commitGraphWorker(cr: *CommitGraphRun) void {
    var g = git_mod.Git{ .allocator = async_allocator, .io = cr.io, .environ = cr.environ, .root = cr.root, .git_dir = @constCast(cr.git_dir) };
    g.ensureCommitGraph();
    for (g.command_log.items) |e| async_allocator.free(e);
    g.command_log.deinit(async_allocator);
    _ = cr.loop.tryPostEvent(.commit_graph_done) catch false;
}

/// A background pull/merge-request status fetch (via the `gh`/`glab` CLI), run
/// off the UI loop so the network call never blocks navigation. Posts
/// `.pr_status_done`; the result is applied on the UI thread.
const PrStatusRun = struct {
    io: std.Io,
    loop: *vaxis.Loop(Event),
    root: []u8,
    environ: *std.process.Environ.Map,
    result: ?app_mod.PrStatusSnapshot = null,
};

fn prStatusWorker(pr: *PrStatusRun) void {
    pr.result = app_mod.PrStatusSnapshot.load(async_allocator, pr.io, pr.environ, pr.root);
    _ = pr.loop.tryPostEvent(.pr_status_done) catch false;
}

/// A slow git mutation (merge/rebase/bisect/…) run off the UI loop on a
/// page-allocator Git. Posts `.mutation_done` so the loop can surface the
/// result and refresh on the UI thread.
const MutationRun = struct {
    io: std.Io,
    loop: *vaxis.Loop(Event),
    root: []u8,
    git_dir: []const u8,
    environ: *std.process.Environ.Map,
    untracked: git_mod.Git.UntrackedFiles = .all,
    mutation: app_mod.Mutation,
    result: ?git_mod.ExecResult = null,
    /// The file list's rows to re-read once the mutation's command is done, so
    /// the list is right when the operation ends (see `ListedStatus`).
    listed: ?app_mod.ListedStatus = null,
};

fn mutationWorker(mr: *MutationRun) void {
    if (mr.listed) |*listed| listed.prepare(async_allocator, mr.io, mr.environ, mr.root, mr.git_dir, mr.mutation);
    mr.result = mr.mutation.run(async_allocator, mr.io, mr.environ, mr.root, mr.git_dir) catch null;
    if (mr.listed) |*listed| listed.load(async_allocator, mr.io, mr.environ, mr.root, mr.git_dir, mr.untracked);
    _ = mr.loop.tryPostEvent(.mutation_done) catch false;
}

/// The one-shot initial repo load (async startup). Loads the full
/// repo off the UI loop on a page-allocator Git and posts `.repo_load_done` so
/// the loop can deep-copy it into the gpa and paint the populated panels.
const RepoLoadRun = struct {
    io: std.Io,
    loop: *vaxis.Loop(Event),
    root: []u8,
    git_dir: []const u8,
    environ: *std.process.Environ.Map,
    branch_sort: model.BranchSortOrder = .date,
    log_order: model.LogOrder = .date,
    untracked: git_mod.Git.UntrackedFiles = .all,
    commit_limit: usize = app_mod.commit_load_batch,
    result: ?model.RepoData = null,
};

fn repoLoadWorker(rl: *RepoLoadRun) void {
    rl.result = app_mod.loadRepoDataAsync(async_allocator, rl.io, rl.environ, rl.root, rl.git_dir, rl.branch_sort, rl.log_order, rl.untracked, rl.commit_limit);
    _ = rl.loop.tryPostEvent(.repo_load_done) catch false;
}

/// A per-view scoped refresh: loads just the requested slow
/// views (branches/commits/tags/…) off the UI loop and posts `.scoped_load_done`
/// so the loop can apply each into its view. `grep`/`author`/`path` are
/// page-allocated copies of the active Commits filter, freed when done.
const ScopedLoadRun = struct {
    io: std.Io,
    loop: *vaxis.Loop(Event),
    root: []u8,
    git_dir: []const u8,
    environ: *std.process.Environ.Map,
    scopes: app_mod.ScopeSet,
    grep: ?[]u8 = null,
    author: ?[]u8 = null,
    path: ?[]u8 = null,
    branch_sort: model.BranchSortOrder = .date,
    log_order: model.LogOrder = .date,
    untracked: git_mod.Git.UntrackedFiles = .all,
    commit_limit: usize = app_mod.commit_load_batch,
    result: ?app_mod.ScopedData = null,

    fn freeFilters(self: *ScopedLoadRun) void {
        if (self.grep) |g| async_allocator.free(g);
        if (self.author) |a| async_allocator.free(a);
        if (self.path) |p| async_allocator.free(p);
        self.grep = null;
        self.author = null;
        self.path = null;
    }
};

fn scopedLoadWorker(sr: *ScopedLoadRun) void {
    sr.result = app_mod.loadScopesAsync(async_allocator, sr.io, sr.environ, sr.root, sr.git_dir, sr.scopes, .{
        .grep = sr.grep,
        .author = sr.author,
        .path = sr.path,
    }, sr.branch_sort, sr.log_order, sr.untracked, sr.commit_limit);
    _ = sr.loop.tryPostEvent(.scoped_load_done) catch false;
}

/// An off-thread AI commit-authoring request (one per field). Owns its command
/// and title copies plus the generated result; borrows the stable repo strings.
/// Carries the revision tokens captured at request time so the result can be
/// applied or discarded on the UI thread. `root`/`git_dir`/`environ` outlive the
/// worker (they belong to the app's Git), so a closed dialog can't dangle it.
const AiGenRun = struct {
    io: std.Io,
    loop: *vaxis.Loop(Event),
    root: []u8,
    git_dir: []const u8,
    environ: *std.process.Environ.Map,
    command: []u8,
    /// Configured commit-instructions path (empty = the default under .ziggity/).
    instructions: []u8,
    current_title: []u8,
    field: aiauthor_mod.Field,
    limits: aiauthor_mod.Limits = .{},
    /// Which changes to describe (inline value, copied from the request).
    source: aiauthor_mod.DiffSource = .{},
    dialog_generation: u64 = 0,
    revision: u64 = 0,
    staged_signature: u64 = 0,
    result: ?[]u8 = null,
    failed: bool = false,
    /// On failure, a short reason (owned): the ai_command's stderr, or what is
    /// wrong with the configured instructions file. Surfaced in the dialog and
    /// the status bar so the user sees *why* generation failed. Null if none.
    error_detail: ?[]u8 = null,

    fn free(self: *AiGenRun) void {
        async_allocator.free(self.command);
        async_allocator.free(self.instructions);
        async_allocator.free(self.current_title);
        if (self.result) |r| async_allocator.free(r);
        self.result = null;
        if (self.error_detail) |e| async_allocator.free(e);
        self.error_detail = null;
    }
};

fn runAiGen(ag: *AiGenRun) void {
    var wgit = git_mod.Git{
        .allocator = async_allocator,
        .io = ag.io,
        .environ = ag.environ,
        .root = ag.root,
        .git_dir = @constCast(ag.git_dir),
    };
    defer {
        for (wgit.command_log.items) |e| async_allocator.free(e);
        wgit.command_log.deinit(async_allocator);
    }
    if (aiauthor_mod.generate(async_allocator, &wgit, ag.command, ag.field, ag.current_title, ag.limits, ag.source, ag.instructions, &ag.error_detail)) |text| {
        ag.result = text;
        ag.failed = false;
    } else |_| {
        ag.result = null;
        ag.failed = true;
    }
}

fn aiTitleWorker(ag: *AiGenRun) void {
    runAiGen(ag);
    _ = ag.loop.tryPostEvent(.ai_title_done) catch false;
}

fn aiDescWorker(ag: *AiGenRun) void {
    runAiGen(ag);
    _ = ag.loop.tryPostEvent(.ai_desc_done) catch false;
}

/// Off-loop PR-description generation: gather `refLog`/`refDiff` for the range,
/// run `generatePrDoc`, and post `.pr_gen_done`. Result strings are async-owned.
const PrGenRun = struct {
    io: std.Io,
    loop: *vaxis.Loop(Event),
    root: []u8,
    git_dir: []const u8,
    environ: *std.process.Environ.Map,
    command: []u8,
    /// Configured pr-instructions path (empty = the default under .ziggity/).
    instructions: []u8,
    base: []u8,
    target: []u8,
    subject: []u8,
    three_dot: bool,
    generation: u64,
    title: ?[]u8 = null,
    body: ?[]u8 = null,
    failed: bool = false,
    /// On failure, a short reason (owned) for the preview: an unusable
    /// instructions file, or the ai_command's own error. Null if none.
    error_detail: ?[]u8 = null,

    fn free(self: *PrGenRun) void {
        async_allocator.free(self.command);
        async_allocator.free(self.instructions);
        async_allocator.free(self.base);
        async_allocator.free(self.target);
        async_allocator.free(self.subject);
        if (self.title) |t| async_allocator.free(t);
        if (self.body) |b| async_allocator.free(b);
        self.title = null;
        self.body = null;
        if (self.error_detail) |e| async_allocator.free(e);
        self.error_detail = null;
    }
};

fn prGenWorker(pr: *PrGenRun) void {
    var wgit = git_mod.Git{
        .allocator = async_allocator,
        .io = pr.io,
        .environ = pr.environ,
        .root = pr.root,
        .git_dir = @constCast(pr.git_dir),
    };
    defer {
        for (wgit.command_log.items) |e| async_allocator.free(e);
        wgit.command_log.deinit(async_allocator);
    }
    const log: []const u8 = wgit.refLog(pr.base, pr.target, 200) catch "";
    defer if (log.len != 0) async_allocator.free(@constCast(log));
    const diff: []const u8 = wgit.refDiff(pr.base, pr.target, pr.three_dot) catch "";
    defer if (diff.len != 0) async_allocator.free(@constCast(diff));
    const ctx = aiauthor_mod.DocContext{ .subject = pr.subject, .commit_log = log, .diff = diff };
    if (aiauthor_mod.generatePrDoc(async_allocator, &wgit, pr.command, ctx, pr.instructions, &pr.error_detail)) |doc| {
        pr.title = doc.title;
        pr.body = doc.body;
        pr.failed = false;
    } else |_| {
        pr.failed = true;
    }
    _ = pr.loop.tryPostEvent(.pr_gen_done) catch false;
}

// The ticker always wakes at this fast cadence so the spinner animates smoothly
// and a newly-started op begins spinning within one tick — instead of staying
// stuck on the first frame until a long idle sleep finishes.
const spinner_tick_ms: u64 = 80;
const spinner_tick = std.Io.Duration.fromMilliseconds(spinner_tick_ms);
// The idle background working-tree refresh cadence is configurable
// (`refresh_interval_secs`); see `refreshTickerRun`.
const focus_events_set = "\x1b[?1004h";
const focus_events_reset = "\x1b[?1004l";

const RefreshTicker = struct {
    io: std.Io,
    loop: *vaxis.Loop(Event),
    app: *app_mod.App,
    stop: std.atomic.Value(bool) = .init(false),
};

/// Copy the settings this module keeps outside `app.config` (the theme and the
/// word-diff switch, read on every drawn cell). Called at startup and after a
/// switch to another repository, which may have loaded a different config.
fn applyConfigCaches(app: *const app_mod.App) void {
    ui_theme = app.config.theme;
    word_diff_enabled = app.config.highlight_word_diff;
}

pub fn run(init: std.process.Init, app: *app_mod.App) !void {
    const io = init.io;
    const allocator = init.gpa;
    applyConfigCaches(app);
    defer deinitWordCache();
    defer app_mod.deinitWrapCache();
    defer app_mod.deinitLineIndexCache();
    defer app_mod.deinitSplitRowsCache();
    defer app_mod.deinitSplitWrapCache();
    defer app_mod.deinitHunkLinesCache();
    defer app_mod.deinitChangeHunksCache();

    var tty_buffer: [1024]u8 = undefined;
    // Opening /dev/tty (+ switching it to raw mode) fails when there's no
    // controlling terminal — stdin/stdout redirected, a pipe, cron/CI, etc.
    // Surface that as a typed error so `main` can print a clear message.
    var tty = vaxis.Tty.init(io, &tty_buffer) catch return error.NoTerminal;
    defer tty.deinit();

    var vx = try vaxis.init(io, allocator, init.environ_map, .{
        .kitty_keyboard_flags = .{ .report_events = true },
        // vaxis's parser decodes an OSC 52 clipboard *reply* (`OSC 52 ; c ; <b64>`)
        // into a `paste` event allocated with this allocator, and unwraps it
        // unconditionally — without one, a terminal or multiplexer that answers
        // our OSC 52 writes (`copyToSystemClipboard`) crashes the input thread
        // with "attempt to use null value". `Event` has no `paste` variant, so
        // vaxis frees the decoded text itself with the same allocator.
        .system_clipboard_allocator = allocator,
    });
    defer vx.deinit(allocator, tty.writer());
    // Measure grapheme widths for wrapping exactly as the renderer does.
    app_mod.wrap_width_method = vx.screen.width_method;

    var loop: vaxis.Loop(Event) = .init(io, &tty, &vx);
    try loop.start();
    try loop.installResizeHandler();
    defer loop.stop();
    // The SIGWINCH handler vaxis installs keeps `&loop` (a local of this frame)
    // in a process-wide table that `Tty.deinit` does not touch. Unregister it
    // before the loop is torn down so a resize arriving during
    // `app.deinit()`/process exit can't run the callback on dead stack.
    defer loop.uninstallResizeHandler();

    var refresh_ticker: RefreshTicker = .{ .io = io, .loop = &loop, .app = app };
    var refresh_future = try io.concurrent(refreshTickerRun, .{&refresh_ticker});
    defer {
        // Cancel the ticker's in-progress sleep so quitting returns immediately
        // instead of blocking until it next wakes (up to the idle interval).
        refresh_ticker.stop.store(true, .release);
        refresh_future.cancel(io);
    }

    const writer = tty.writer();
    try vx.enterAltScreen(writer);
    try vx.setMouseMode(writer, true);
    // Bracketed paste: the terminal wraps pasted text in markers so a pasted
    // newline arrives as content, not as an Enter that would submit a dialog.
    try vx.setBracketedPaste(writer, true);
    try writer.writeAll(focus_events_set);
    try writer.flush();
    defer {
        writer.writeAll(focus_events_reset) catch {};
        writer.flush() catch {};
    }
    try vx.queryTerminal(writer, .fromSeconds(1));
    defer status_reporter.clear(&vx, writer);

    var async_job: AsyncJob = undefined;
    var async_future: ?std.Io.Future(void) = null;
    defer if (async_future) |*f| {
        f.await(io);
        if (async_job.result) |*r| r.deinit(async_allocator);
        async_job.freeTargets();
    };

    var preview_run: PreviewRun = undefined;
    var preview_future: ?std.Io.Future(void) = null;
    // Preview and worktree workers are read-only (git diff/show/status), so on
    // quit we cancel them — interrupting their git call so a large-diff preview
    // or status read doesn't delay shutdown. (cancel still awaits the worker's
    // return, so freeing its run struct stays safe.)
    defer if (preview_future) |*f| {
        f.cancel(io);
        if (preview_run.result) |r| async_allocator.free(r);
        // The job is page-allocated (see `buildPreviewJob`); free it with the
        // page allocator, not the worker's smp allocator.
        preview_run.job.deinit(std.heap.page_allocator);
    };

    var worktree_run: WorktreeRun = undefined;
    var worktree_future: ?std.Io.Future(void) = null;
    defer if (worktree_future) |*f| {
        f.cancel(io);
        if (worktree_run.result) |*r| r.deinit(async_allocator);
    };

    var ext_check_run: ExternalCheckRun = undefined;
    var ext_check_future: ?std.Io.Future(void) = null;
    defer if (ext_check_future) |*f| f.cancel(io); // just a u64, nothing to free

    var graph_run: GraphRun = undefined;
    var graph_future: ?std.Io.Future(void) = null;
    defer if (graph_future) |*f| {
        f.cancel(io);
        if (graph_run.result) |r| async_allocator.free(r);
        if (graph_run.parents) |p| async_allocator.free(p);
    };

    var bg_fetch_run: BgFetchRun = undefined;
    var bg_fetch_future: ?std.Io.Future(void) = null;
    defer if (bg_fetch_future) |*f| f.cancel(io);
    var update_check_run: UpdateCheckRun = undefined;
    var update_check_future: ?std.Io.Future(void) = null;
    defer if (update_check_future) |*f| f.cancel(io);
    var commit_graph_run: CommitGraphRun = undefined;
    var commit_graph_future: ?std.Io.Future(void) = null;
    defer if (commit_graph_future) |*f| f.cancel(io); // a pure cache, safe to interrupt

    var pr_status_run: PrStatusRun = undefined;
    var pr_status_future: ?std.Io.Future(void) = null;
    defer if (pr_status_future) |*f| {
        f.cancel(io);
        if (pr_status_run.result) |*r| r.deinit(async_allocator);
    };

    var mutation_run: MutationRun = undefined;
    var mutation_future: ?std.Io.Future(void) = null;
    defer if (mutation_future) |*f| {
        f.await(io);
        if (mutation_run.result) |*r| r.deinit(async_allocator);
        if (mutation_run.listed) |*l| l.deinit(async_allocator);
        // The mutation payload is page-allocated (see `requestMutation`); free it
        // with the page allocator, not the worker's smp allocator.
        mutation_run.mutation.deinit(std.heap.page_allocator);
    };

    // AI commit-authoring workers (one per field), each single-flight.
    var ai_title_run: AiGenRun = undefined;
    var ai_title_future: ?std.Io.Future(void) = null;
    defer if (ai_title_future) |*f| {
        f.await(io);
        ai_title_run.free();
    };
    var ai_desc_run: AiGenRun = undefined;
    var ai_desc_future: ?std.Io.Future(void) = null;
    defer if (ai_desc_future) |*f| {
        f.await(io);
        ai_desc_run.free();
    };

    var pr_gen_run: PrGenRun = undefined;
    var pr_gen_future: ?std.Io.Future(void) = null;
    defer if (pr_gen_future) |*f| {
        f.await(io);
        pr_gen_run.free();
    };

    var render_ctx = RenderCtx{ .vx = &vx, .writer = writer, .app = app };
    app.render_hook = .{ .ctx = &render_ctx, .func = renderHook };
    defer app.render_hook = null;

    // Load the repo off-thread: the loop's initial winsize event
    // paints the skeleton with "Loading…" placeholders right away, and the
    // panels fill in when `repo_load_done` lands — no startup freeze, no flash.
    var repo_load_run: RepoLoadRun = .{ .io = io, .loop = &loop, .root = app.git.root, .git_dir = app.git.git_dir, .environ = app.git.environ, .branch_sort = app.git.branch_sort, .log_order = app.git.log_order, .untracked = app.git.untracked_files, .commit_limit = app.commit_limit };
    var repo_load_future: ?std.Io.Future(void) = null;
    defer if (repo_load_future) |*f| {
        f.cancel(io);
        if (repo_load_run.result) |*r| r.deinit(async_allocator);
    };
    app.beginInitialLoad();
    repo_load_future = io.concurrent(repoLoadWorker, .{&repo_load_run}) catch blk: {
        app.applyRepoLoad(null, async_allocator);
        break :blk null;
    };

    var scoped_load_run: ScopedLoadRun = undefined;
    var scoped_load_future: ?std.Io.Future(void) = null;
    defer if (scoped_load_future) |*f| {
        f.cancel(io); // read-only views, safe to interrupt on quit
        if (scoped_load_run.result) |*r| r.deinit(async_allocator);
        scoped_load_run.freeFilters();
    };

    // Size the screen up front so the first in-loop render is correctly sized
    // regardless of whether the initial winsize or the load-done event is
    // processed first (a tiny repo can finish loading before the winsize).
    if (tty.getWinsize()) |ws| {
        vx.resize(allocator, writer, ws) catch {};
    } else |_| {}

    while (app.running) {
        const event = try loop.nextEvent();
        // Motion mouse events flood with any-motion tracking; skip re-rendering
        // when nothing changed.
        var render_needed = true;
        switch (event) {
            .key_press => |key| try app.handleKey(key),
            .mouse => |m| render_needed = try app.handleMouse(m),
            .winsize => |ws| try vx.resize(allocator, tty.writer(), ws),
            .refresh_tick => try app.handleRefreshTick(),
            // Fast tick while something works off-thread: advance the loading
            // spinner only. The worktree refresh rides the slower `.refresh_tick`.
            .spinner_tick => app.spinner_frame +%= 1,
            .anim_tick => if (app.mode == .help) app.advanceHelpBounce() else app.advanceDonut(io),
            .fetch_tick => {
                app.bg_fetch_requested = true;
                // Refresh PR status on the same cadence as the background fetch.
                app.requestPrStatus();
            },
            .external_check_tick => app.requestExternalChangeCheck(),
            .external_check_done => {
                if (ext_check_future) |*f| {
                    f.await(io);
                    ext_check_future = null;
                    app.applyRefsFingerprint(ext_check_run.result);
                }
            },
            .bg_fetch_done => {
                if (bg_fetch_future) |*f| {
                    f.await(io);
                    bg_fetch_future = null;
                    // New remote-tracking refs: refresh the status summary
                    // (ahead/behind) and the branch list (its arrows).
                    app.refreshViews(app_mod.ScopeSet.init(.{ .files = true, .branches = true }));
                }
            },
            .update_check_done => {
                if (update_check_future) |*f| {
                    f.await(io);
                    update_check_future = null;
                    app.finishUpdateCheck(update_check_run.result);
                }
            },
            .commit_graph_done => {
                if (commit_graph_future) |*f| {
                    f.await(io);
                    commit_graph_future = null;
                }
            },
            .pr_status_done => {
                if (pr_status_future) |*f| {
                    f.await(io);
                    pr_status_future = null;
                    app.applyPrStatus(pr_status_run.result, async_allocator);
                    pr_status_run.result = null;
                }
            },
            .focus_in => try app.handleFocusIn(),
            .focus_out => app.handleFocusOut(),
            // Bracketed paste: while pasting, key events are literal text, not
            // commands — so a pasted newline can't submit a dialog.
            .paste_start => app.pasting = true,
            .paste_end => app.pasting = false,
            .command_done => {
                if (async_future) |*f| {
                    f.await(io);
                    async_future = null;
                    async_job.freeTargets();
                    try app.completeAsync(async_job.op, async_job.result, async_allocator);
                    async_job.result = null;
                }
            },
            .preview_done => {
                if (preview_future) |*f| {
                    f.await(io);
                    preview_future = null;
                    app.completePreview(preview_run.job, preview_run.result, async_allocator);
                    preview_run.result = null;
                }
            },
            .worktree_done => {
                if (worktree_future) |*f| {
                    f.await(io);
                    worktree_future = null;
                    // A failed background refresh is non-critical; the next tick
                    // retries. applyWorktreeSnapshot frees the snapshot either way.
                    app.applyWorktreeSnapshot(worktree_run.result, worktree_run.generation, async_allocator) catch {};
                    worktree_run.result = null;
                }
            },
            .mutation_done => {
                if (mutation_future) |*f| {
                    f.await(io);
                    mutation_future = null;
                    if (mutation_run.listed) |*listed| {
                        app.applyListedStatus(listed);
                        listed.deinit(async_allocator);
                        mutation_run.listed = null;
                    }
                    try app.completeMutation(mutation_run.mutation, mutation_run.result, async_allocator);
                    mutation_run.result = null;
                }
            },
            .repo_load_done => {
                if (repo_load_future) |*f| {
                    f.await(io);
                    repo_load_future = null;
                    app.applyRepoLoad(repo_load_run.result, async_allocator);
                    repo_load_run.result = null;
                }
            },
            .scoped_load_done => {
                if (scoped_load_future) |*f| {
                    f.await(io);
                    scoped_load_future = null;
                    app.applyScopedLoad(scoped_load_run.result, async_allocator);
                    scoped_load_run.result = null;
                    scoped_load_run.freeFilters();
                }
            },
            .graph_done => {
                if (graph_future) |*f| {
                    f.await(io);
                    graph_future = null;
                    // Paint each author name (0x1f-sentinel-wrapped by the log
                    // format) in its own palette colour before the graph is stored.
                    if (graph_run.result) |raw| {
                        if (recolorGraphAuthors(async_allocator, raw)) |colored| {
                            async_allocator.free(raw);
                            graph_run.result = colored;
                        } else |_| {}
                    }
                    commitgraph_mod.complete(app, graph_run.result, graph_run.parents, graph_run.generation, async_allocator);
                    graph_run.result = null;
                    graph_run.parents = null;
                }
            },
            .ai_title_done => {
                if (ai_title_future) |*f| {
                    f.await(io);
                    ai_title_future = null;
                    app.applyAiResult(.title, ai_title_run.dialog_generation, ai_title_run.revision, ai_title_run.staged_signature, if (ai_title_run.failed) null else ai_title_run.result, ai_title_run.error_detail) catch {};
                    ai_title_run.free();
                    render_needed = true;
                }
            },
            .ai_desc_done => {
                if (ai_desc_future) |*f| {
                    f.await(io);
                    ai_desc_future = null;
                    app.applyAiResult(.description, ai_desc_run.dialog_generation, ai_desc_run.revision, ai_desc_run.staged_signature, if (ai_desc_run.failed) null else ai_desc_run.result, ai_desc_run.error_detail) catch {};
                    ai_desc_run.free();
                    render_needed = true;
                }
            },
            .pr_gen_done => {
                if (pr_gen_future) |*f| {
                    f.await(io);
                    pr_gen_future = null;
                    app.applyPrDoc(pr_gen_run.generation, if (pr_gen_run.failed) null else pr_gen_run.title, if (pr_gen_run.failed) null else pr_gen_run.body, pr_gen_run.error_detail) catch {};
                    pr_gen_run.free();
                    render_needed = true;
                }
            },
        }

        // Push any queued text to the system clipboard (OSC 52).
        if (app.clipboard_request) |text| {
            vx.copyToSystemClipboard(writer, text, allocator) catch {};
            allocator.free(text);
            app.clipboard_request = null;
        }

        // Open the selected file in the editor. A terminal editor needs the
        // terminal, so suspend the TUI and resume on exit; a GUI editor just
        // launches. This must happen on the UI thread (it drives the tty).
        if (app.editor_request) |req| {
            app.editor_request = null;
            runEditor(&loop, &vx, &tty, writer, io, app, req);
            // If this was a conflicted file, re-read it and auto-stage when the
            // markers are gone (edit-in-editor resolution path).
            if (req.resolve_conflict_path) |path| {
                app.completeConflictEdit(path) catch {};
                app.allocator.free(path);
            }
            app.allocator.free(req.command);
            render_needed = true;
        }

        // A queued in-process re-root (entering/leaving a worktree or submodule):
        // drain the read-only background workers — they borrow the old `root` —
        // switch repositories, then start a fresh load against the new root.
        // Mutations/network ops are gated by `foregroundBusy` in the request, so
        // only these read-only futures can be in flight here.
        if (app.reroot_request) |new_root| {
            if (preview_future) |*f| {
                f.await(io);
                preview_future = null;
                if (preview_run.result) |r| async_allocator.free(r);
                preview_run.result = null;
                // The in-flight job is page-allocated (`buildPreviewJob`) and
                // would otherwise leak on every re-root.
                preview_run.job.deinit(std.heap.page_allocator);
            }
            if (worktree_future) |*f| {
                f.await(io);
                worktree_future = null;
                if (worktree_run.result) |*r| r.deinit(async_allocator);
                worktree_run.result = null;
            }
            if (bg_fetch_future) |*f| {
                f.await(io);
                bg_fetch_future = null;
            }
            // The worker borrows the old root. A first write can take tens of
            // seconds on a huge repo, so cancel rather than wait; it's a cache.
            if (commit_graph_future) |*f| {
                f.cancel(io);
                commit_graph_future = null;
            }
            app.commit_graph_requested = false;
            if (pr_status_future) |*f| {
                f.await(io);
                pr_status_future = null;
                if (pr_status_run.result) |*r| r.deinit(async_allocator);
                pr_status_run.result = null;
            }
            if (scoped_load_future) |*f| {
                f.await(io);
                scoped_load_future = null;
                if (scoped_load_run.result) |*r| r.deinit(async_allocator);
                scoped_load_run.result = null;
                scoped_load_run.freeFilters();
            }
            if (repo_load_future) |*f| {
                f.await(io);
                repo_load_future = null;
                if (repo_load_run.result) |*r| r.deinit(async_allocator);
                repo_load_run.result = null;
            }

            app.reroot_request = null;
            const push = app.reroot_push;
            app.reRootTo(new_root, push) catch {};
            app.allocator.free(new_root);
            // The switch may have loaded another repository's config; refresh
            // what this module copies out of it.
            applyConfigCaches(app);

            // On a successful switch the app marks an initial load pending; start
            // it against the new root. (A failed switch leaves the app unchanged.)
            if (app.initial_load_pending) {
                repo_load_run = .{ .io = io, .loop = &loop, .root = app.git.root, .git_dir = app.git.git_dir, .environ = app.git.environ, .branch_sort = app.git.branch_sort, .log_order = app.git.log_order, .untracked = app.git.untracked_files, .commit_limit = app.commit_limit };
                repo_load_future = io.concurrent(repoLoadWorker, .{&repo_load_run}) catch blk: {
                    app.applyRepoLoad(null, async_allocator);
                    break :blk null;
                };
            }
            render_needed = true;
        }

        // Start a queued network op once nothing else is in flight.
        if (async_future == null) {
            if (app.async_requested) |op| {
                app.async_requested = null;
                app.async_active = true;
                async_job = .{ .io = io, .loop = &loop, .root = app.git.root, .environ = app.git.environ, .op = op };
                // A first push of an upstream-less branch carries the target
                // (copied: the worker must not borrow app state it outlives).
                if (op == .push_set_upstream or op == .push_tag) {
                    if (app.push_upstream_remote) |r| async_job.upstream_remote = async_allocator.dupe(u8, r) catch null;
                    if (app.push_upstream_branch) |b| async_job.upstream_branch = async_allocator.dupe(u8, b) catch null;
                }
                // A per-remote fetch or prune carries the remote name (appended
                // after "fetch" / "remote prune").
                if (op == .fetch_remote or op == .prune_remote) {
                    if (app.fetch_remote_name) |r| async_job.upstream_remote = async_allocator.dupe(u8, r) catch null;
                }
                // Fetch ops carry the prune flag forced by `fetch_prune_mode`, if any.
                if (op.isFetch()) async_job.fetch_prune_arg = app.config.fetch_prune_mode.arg();
                // Attach entered credentials (a cloned, askpass-wired env) when
                // available; on clone failure fall back to the bare env.
                if (credentials_mod.gitCredentialsSet(app)) {
                    async_job.cred_environ = credentials_mod.buildCredentialEnv(app, async_allocator) catch null;
                }
                async_future = io.concurrent(asyncWorker, .{&async_job}) catch blk: {
                    if (async_job.cred_environ) |*e| {
                        e.deinit();
                        async_job.cred_environ = null;
                    }
                    async_job.freeTargets();
                    app.async_active = false;
                    try app.completeAsync(op, null, async_allocator);
                    break :blk null;
                };
                render_needed = true;
            }
        }

        // Start the next queued preview once no preview worker is in flight.
        // Rapid selection moves coalesce: only the latest wanted job is kept,
        // so intermediate items are skipped rather than each spawning git.
        if (preview_future == null) {
            if (app.takePreviewJob()) |job| {
                preview_run = .{ .io = io, .loop = &loop, .root = app.git.root, .job = job };
                preview_future = io.concurrent(previewWorker, .{&preview_run}) catch blk: {
                    app.completePreview(job, null, async_allocator);
                    break :blk null;
                };
                render_needed = true;
            }
        }

        // Start the queued background working-tree refresh (the 1.5s tick) off
        // the loop, so the periodic git status never blocks navigation.
        if (worktree_future == null) {
            if (app.takeWorktreeRefresh()) |generation| {
                worktree_run = .{
                    .io = io,
                    .loop = &loop,
                    .root = app.git.root,
                    .git_dir = app.git.git_dir,
                    .environ = app.git.environ,
                    .untracked = app.git.untracked_files,
                    .generation = generation,
                    .result = null,
                };
                worktree_future = io.concurrent(worktreeWorker, .{&worktree_run}) catch blk: {
                    app.applyWorktreeSnapshot(null, generation, async_allocator) catch {};
                    break :blk null;
                };
            }
        }

        // Start a queued external-change check (the cheap refs poll) off the loop.
        if (ext_check_future == null and app.takeExternalChangeCheck()) {
            ext_check_run = .{
                .io = io,
                .loop = &loop,
                .root = app.git.root,
                .git_dir = app.git.git_dir,
                .environ = app.git.environ,
                .result = null,
            };
            ext_check_future = io.concurrent(externalCheckWorker, .{&ext_check_run}) catch blk: {
                app.applyRefsFingerprint(null); // clears the in-flight guard
                break :blk null;
            };
        }

        // Start a queued commit-graph load (ctrl+l) off the loop.
        if (graph_future == null) {
            if (commitgraph_mod.takeLoad(app)) |req| {
                graph_run = .{
                    .io = io,
                    .loop = &loop,
                    .root = app.git.root,
                    .environ = app.git.environ,
                    .all = req.all,
                    .include_upstream = req.include_upstream,
                    .log_order = app.git.log_order,
                    .generation = req.generation,
                    .result = null,
                };
                graph_future = io.concurrent(graphWorker, .{&graph_run}) catch blk: {
                    commitgraph_mod.complete(app, null, null, req.generation, async_allocator);
                    break :blk null;
                };
                render_needed = true;
            }
        }

        // Start a queued background auto-fetch off the loop — but never while a
        // user's own network op is in flight (they'd contend / double-prompt).
        if (bg_fetch_future == null and app.bg_fetch_requested and !app.async_active) {
            app.bg_fetch_requested = false;
            bg_fetch_run = .{ .io = io, .loop = &loop, .root = app.git.root, .environ = app.git.environ, .prune_arg = app.config.fetch_prune_mode.arg() };
            bg_fetch_future = io.concurrent(bgFetchWorker, .{&bg_fetch_run}) catch null;
        }

        // Start a queued background commit-graph refresh off the loop.
        if (commit_graph_future == null and app.commit_graph_requested) {
            app.commit_graph_requested = false;
            commit_graph_run = .{ .io = io, .loop = &loop, .root = app.git.root, .git_dir = app.git.git_dir, .environ = app.git.environ };
            commit_graph_future = io.concurrent(commitGraphWorker, .{&commit_graph_run}) catch null;
        }

        // Start a queued background PR-status fetch (via `gh`/`glab`) off the
        // loop. Independent of `git fetch`, and single-in-flight.
        if (pr_status_future == null and app.pr_status_requested) {
            app.pr_status_requested = false;
            pr_status_run = .{ .io = io, .loop = &loop, .root = app.git.root, .environ = app.git.environ };
            pr_status_future = io.concurrent(prStatusWorker, .{&pr_status_run}) catch null;
        }

        // Flush any pending stage/unstage toggles into a coalesced off-thread
        // batch (queued as a mutation below) so rapid space-staging never blocks
        // the UI thread on a synchronous `git add`.
        staging_mod.tryFlushStaging(app);

        // Start the queued slow mutation off the loop. Single in-flight; the
        // input gate keeps another mutation from being requested meanwhile.
        if (mutation_future == null) {
            if (app.takeMutation()) |mutation| {
                mutation_run = .{
                    .io = io,
                    .loop = &loop,
                    .root = app.git.root,
                    .git_dir = app.git.git_dir,
                    .environ = app.git.environ,
                    .untracked = app.git.untracked_files,
                    .mutation = mutation,
                    .result = null,
                    .listed = app.takeListedPaths(mutation, async_allocator),
                };
                mutation_future = io.concurrent(mutationWorker, .{&mutation_run}) catch blk: {
                    if (mutation_run.listed) |*l| l.deinit(async_allocator);
                    mutation_run.listed = null;
                    try app.completeMutation(mutation, null, async_allocator);
                    break :blk null;
                };
                render_needed = true;
            }
        }

        // Start a queued per-view scoped refresh off the loop. Single in-flight;
        // further requests accumulate and run after this one. The active Commits
        // filter is copied for the worker so a filtered list stays filtered.
        if (scoped_load_future == null) {
            if (app.takeScopes()) |scopes| {
                const filters = app.logFilters();
                scoped_load_run = .{
                    .io = io,
                    .loop = &loop,
                    .root = app.git.root,
                    .git_dir = app.git.git_dir,
                    .environ = app.git.environ,
                    .scopes = scopes,
                    .grep = if (filters.grep) |g| async_allocator.dupe(u8, g) catch null else null,
                    .author = if (filters.author) |x| async_allocator.dupe(u8, x) catch null else null,
                    .path = if (filters.path) |p| async_allocator.dupe(u8, p) catch null else null,
                    .branch_sort = app.git.branch_sort, .log_order = app.git.log_order,
                    .untracked = app.git.untracked_files,
                    .commit_limit = app.commit_limit,
                    .result = null,
                };
                scoped_load_future = io.concurrent(scopedLoadWorker, .{&scoped_load_run}) catch blk: {
                    app.applyScopedLoad(null, async_allocator);
                    scoped_load_run.freeFilters();
                    break :blk null;
                };
                render_needed = true;
            }
        }

        // Start a queued AI commit-title generation off the loop (single-flight).
        if (ai_title_future == null) {
            if (app.commit_ai_title_req) |req| {
                ai_title_run = .{
                    .io = io,
                    .loop = &loop,
                    .root = app.git.root,
                    .git_dir = app.git.git_dir,
                    .environ = app.git.environ,
                    .command = async_allocator.dupe(u8, app.config.ai_command.get()) catch "",
                    .instructions = async_allocator.dupe(u8, app.config.ai_commit_instructions.get()) catch "",
                    .current_title = async_allocator.dupe(u8, req.current_title) catch "",
                    .field = .title,
                    .limits = req.limits,
                    .source = req.source,
                    .dialog_generation = req.dialog_generation,
                    .revision = req.revision,
                    .staged_signature = req.staged_signature,
                };
                app.clearAiRequest(.title);
                ai_title_future = io.concurrent(aiTitleWorker, .{&ai_title_run}) catch blk: {
                    app.applyAiResult(.title, ai_title_run.dialog_generation, ai_title_run.revision, ai_title_run.staged_signature, null, null) catch {};
                    ai_title_run.free();
                    break :blk null;
                };
                render_needed = true;
            }
        }

        // Likewise for the AI commit-description generation.
        if (ai_desc_future == null) {
            if (app.commit_ai_desc_req) |req| {
                ai_desc_run = .{
                    .io = io,
                    .loop = &loop,
                    .root = app.git.root,
                    .git_dir = app.git.git_dir,
                    .environ = app.git.environ,
                    .command = async_allocator.dupe(u8, app.config.ai_command.get()) catch "",
                    .instructions = async_allocator.dupe(u8, app.config.ai_commit_instructions.get()) catch "",
                    .current_title = async_allocator.dupe(u8, req.current_title) catch "",
                    .field = .description,
                    .limits = req.limits,
                    .source = req.source,
                    .dialog_generation = req.dialog_generation,
                    .revision = req.revision,
                    .staged_signature = req.staged_signature,
                };
                app.clearAiRequest(.description);
                ai_desc_future = io.concurrent(aiDescWorker, .{&ai_desc_run}) catch blk: {
                    app.applyAiResult(.description, ai_desc_run.dialog_generation, ai_desc_run.revision, ai_desc_run.staged_signature, null, null) catch {};
                    ai_desc_run.free();
                    break :blk null;
                };
                render_needed = true;
            }
        }

        // Start a queued AI PR-description generation off the loop (single-flight).
        if (pr_gen_future == null) {
            if (app.pr_gen_requested) |req| {
                pr_gen_run = .{
                    .io = io,
                    .loop = &loop,
                    .root = app.git.root,
                    .git_dir = app.git.git_dir,
                    .environ = app.git.environ,
                    .command = async_allocator.dupe(u8, app.config.ai_command.get()) catch "",
                    .instructions = async_allocator.dupe(u8, app.config.ai_pr_instructions.get()) catch "",
                    .base = async_allocator.dupe(u8, req.base) catch "",
                    .target = async_allocator.dupe(u8, req.target) catch "",
                    .subject = async_allocator.dupe(u8, req.subject) catch "",
                    .three_dot = req.three_dot,
                    .generation = req.generation,
                };
                app.clearPrRequest();
                pr_gen_future = io.concurrent(prGenWorker, .{&pr_gen_run}) catch blk: {
                    app.applyPrDoc(pr_gen_run.generation, null, null, null) catch {};
                    pr_gen_run.free();
                    break :blk null;
                };
                render_needed = true;
            }
        }

        // Everything has loaded and nothing else is running: the moment to look
        // for a newer ziggity release, out of the way of anything the user is
        // waiting for. A look the user asked for starts right away.
        const all_loaded = !app.foregroundBusy() and preview_future == null and worktree_future == null and
            scoped_load_future == null and commit_graph_future == null and pr_status_future == null;
        if (update_check_future == null and app.takeUpdateCheck(all_loaded)) {
            update_check_run = .{ .io = io, .loop = &loop, .environ = app.git.environ };
            update_check_future = io.concurrent(updateCheckWorker, .{&update_check_run}) catch blk: {
                app.finishUpdateCheck(null);
                break :blk null;
            };
        }

        // Reflect foreground-busy state for the ticker (spinner animation speed).
        // Speed the ticker up (to animate the spinner + repaint) while a
        // foreground op runs OR a preview is still loading off-thread.
        app.busy_flag.store(app.foregroundBusy() or app.preview_loading or app.commitAiGenerating() or app.pr_gen_active, .release);
        // Reflect whether the about-splash animation wants continuous ticks.
        app.animate_flag.store(app.wantsAnimation(), .release);

        // Wall-clock time for the branches "time ago" column (unix seconds).
        app.now_unix = @intCast(@divFloor(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s));

        if (render_needed) try renderAndFlush(&vx, writer, app);
    }
}

/// Launch the requested editor on the file. A GUI editor (`suspend_tui` false)
/// is spawned with its stdio sent to /dev/null so it can't scribble on the alt
/// screen, and reaped. A terminal editor needs the terminal: stop the input
/// loop, leave the alt screen and restore cooked mode, run it to completion,
/// then re-enter raw + alt screen, restart the loop, and force a full repaint.
fn runEditor(
    loop: *vaxis.Loop(Event),
    vx: *vaxis.Vaxis,
    tty: *vaxis.Tty,
    writer: *std.Io.Writer,
    io: std.Io,
    app: *app_mod.App,
    req: app_mod.EditorRequest,
) void {
    const argv = [_][]const u8{ "sh", "-c", req.command };

    if (!req.suspend_tui) {
        var child = std.process.spawn(io, .{
            .argv = &argv,
            .cwd = .{ .path = app.git.root },
            .environ_map = app.git.environ,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch return;
        _ = child.wait(io) catch {};
        return;
    }

    // Hand the terminal to a terminal editor. `tty.fd`/`tty.termios` exist only
    // on the real (posix) Tty, not the test stub — gate the raw/cooked switch.
    const has_termios = @hasField(vaxis.Tty, "fd") and @hasField(vaxis.Tty, "termios");
    loop.stop();
    // Drop whatever the stopped reader left queued: key events point their
    // `text` into a grapheme cache on that thread's (now dead) stack, and
    // `stop()` itself provokes a DSR reply that parses as a stray key. The new
    // reader posts a fresh winsize on start, so nothing needed is lost.
    while (loop.tryEvent() catch null) |_| {}
    // Fully hand the terminal back before spawning the editor. `resetState` pops
    // the kitty keyboard protocol — whose key-release and modifier-change reports
    // would otherwise reach the editor as stray escape sequences (a `:` typed in
    // vim showing up doubled, a glyph on every shift release) — and disables mouse
    // and bracketed paste, all while tracking vaxis's own state so the resume
    // below re-enables each exactly once. (Just exiting the alt screen, as before,
    // left these modes on: the editor saw garbage, and the unbalanced kitty push
    // meant the protocol was still active after ziggity itself exited.) Focus
    // events are ziggity's own mode, not tracked by vaxis, so reset them here too.
    vx.resetState(writer) catch {};
    writer.writeAll(focus_events_reset) catch {};
    writer.flush() catch {};
    if (has_termios) std.posix.tcsetattr(tty.fd.handle, .FLUSH, tty.termios) catch {}; // cooked mode
    // vaxis enables win32-input-mode in `Tty.init` and only undoes it in
    // `deinit`. Left on, ConPTY sends the editor key records it cannot parse.
    const has_console_modes = @hasField(vaxis.Tty, "initial_input_mode");
    if (has_console_modes) {
        writer.writeAll("\x1b[?9001l") catch {};
        writer.flush() catch {};
        vaxis.Tty.setConsoleMode(tty.stdin, tty.initial_input_mode) catch {};
        vaxis.Tty.setConsoleMode(tty.stdout, tty.initial_output_mode) catch {};
    }

    if (std.process.spawn(io, .{
        .argv = &argv,
        .cwd = .{ .path = app.git.root },
        .environ_map = app.git.environ,
    })) |child| {
        var c = child;
        _ = c.wait(io) catch {};
    } else |_| {}

    // Reclaim the terminal.
    if (has_console_modes) {
        vaxis.Tty.setConsoleMode(tty.stdin, vaxis.Tty.input_raw_mode) catch {};
        vaxis.Tty.setConsoleMode(tty.stdout, vaxis.Tty.output_raw_mode) catch {};
        writer.writeAll("\x1b[?9001h") catch {};
    }
    if (has_termios) {
        _ = vaxis.Tty.makeRaw(tty.fd.handle) catch {};
    }
    // Re-enable everything `resetState` turned off (mouse, bracketed paste, alt
    // screen), plus ziggity's focus events; `queryTerminal` re-runs
    // `enableDetectedFeatures`, which re-arms the kitty keyboard protocol from the
    // caps detected at startup.
    vx.enterAltScreen(writer) catch {};
    vx.setMouseMode(writer, true) catch {};
    vx.setBracketedPaste(writer, true) catch {};
    writer.writeAll(focus_events_set) catch {};
    writer.flush() catch {};
    vx.queryTerminal(writer, .fromSeconds(1)) catch {};
    loop.start() catch {};
    vx.queueRefresh(); // editor scribbled over the screen: repaint everything
}

/// ASCII spinner frame for `frame` (the renderer maps non-ASCII bytes to '?',
/// so the spinner stays ASCII).
fn spinnerGlyph(frame: usize) []const u8 {
    const frames = [_][]const u8{ "|", "/", "-", "\\" };
    return frames[frame % frames.len];
}

fn refreshTickerRun(state: *RefreshTicker) void {
    // The three cadences below come from the config through atomics on the app
    // (see `App.publishTimerIntervals`) and are re-read on every tick, because
    // switching to a repository with its own config file can change them.
    //
    // Seed the fetch accumulator so the first background fetch fires a few
    // seconds after startup rather than a full interval later.
    const first_fetch_interval_ms: u64 = state.app.fetch_interval_ms.load(.acquire);
    var fetch_ms: u64 = if (first_fetch_interval_ms > 3000) first_fetch_interval_ms - 3000 else 0;
    var ext_ms: u64 = 0;
    var idle_ms: u64 = 0;
    while (!state.stop.load(.acquire)) {
        // Always sleep the short spinner tick so the ticker re-checks the
        // busy state promptly; a freshly-started op then animates within one
        // tick instead of waiting out a long idle sleep.
        std.Io.sleep(state.io, spinner_tick, .awake) catch return;
        if (state.stop.load(.acquire)) return;
        // Idle working-tree refresh cadence (`refresh_interval_secs`, default
        // 10s). A tighter interval makes `git status` thrash a large repo; 0
        // disables the periodic refresh (it still refreshes after ops and on
        // focus).
        const interval_ms: u64 = state.app.refresh_interval_ms.load(.acquire);
        // Background auto-fetch cadence (`fetch_interval_secs`, 0 = off).
        const fetch_interval_ms: u64 = state.app.fetch_interval_ms.load(.acquire);
        // Cheap external-change poll cadence (`external_change_interval_secs`,
        // 0 = off). Much tighter than the working-tree refresh, but only hashes
        // refs.
        const ext_interval_ms: u64 = state.app.external_change_interval_ms.load(.acquire);
        const busy = state.app.busy_flag.load(.acquire);
        // Busy: animate the loading spinner on every fast tick (spinner only — the
        // worktree refresh rides the slower cadence below, so a long preview load
        // can't turn every tick into a `git status` + file-list re-sort).
        if (busy) _ = state.loop.tryPostEvent(.spinner_tick) catch false;
        // The about-splash donut animates on every fast tick while shown.
        if (state.app.animate_flag.load(.acquire)) {
            _ = state.loop.tryPostEvent(.anim_tick) catch false;
        }
        // The periodic working-tree refresh fires at the configured cadence
        // whether busy or idle: a long preview load neither starves it (it still
        // fires each interval) nor spams it (never per fast tick). A timed tick
        // during a foreground op is a no-op — `handleRefreshTick` skips it.
        if (interval_ms > 0) {
            idle_ms += spinner_tick_ms;
            if (idle_ms >= interval_ms) {
                idle_ms = 0;
                _ = state.loop.tryPostEvent(.refresh_tick) catch false;
            }
        }
        // The background fetch and the cheap external-change poll stay paused
        // while busy (no network/git contention during an op or a preview load).
        if (!busy) {
            // Auto-fetch on its own (slower) cadence; a focus-triggered fetch
            // restarts the countdown so the next timed one is a full interval away.
            if (fetch_interval_ms > 0) {
                if (state.app.fetch_timer_reset.swap(false, .acquire)) fetch_ms = 0;
                fetch_ms += spinner_tick_ms;
                if (fetch_ms >= fetch_interval_ms) {
                    fetch_ms = 0;
                    _ = state.loop.tryPostEvent(.fetch_tick) catch false;
                }
            }
            if (ext_interval_ms > 0) {
                ext_ms += spinner_tick_ms;
                if (ext_ms >= ext_interval_ms) {
                    ext_ms = 0;
                    _ = state.loop.tryPostEvent(.external_check_tick) catch false;
                }
            }
        }
    }
}

fn renderAndFlush(vx: *vaxis.Vaxis, writer: anytype, app: *app_mod.App) !void {
    render(vx, app);
    try vx.render(writer);
    try writer.flush();
    status_reporter.update(vx, writer, app.programStatus());
}

/// Tells the terminal what ziggity is doing through the Program Status Protocol
/// (OSC 7501), so it can mark an unfocused tab as busy, waiting on the user, or
/// failed. Called after every frame, but writes only when the status changed.
/// Silent on terminals that did not answer the feature query at startup.
const StatusReporter = struct {
    sent: bool = false,
    state: vaxis.Vaxis.ProgramStatus.State = .idle,
    kind: ?vaxis.Vaxis.ProgramStatus.Kind = null,
    msg_buf: [256]u8 = undefined,
    msg_len: usize = 0,

    fn update(self: *StatusReporter, vx: *vaxis.Vaxis, writer: *std.Io.Writer, status: app_mod.ProgramStatus) void {
        if (!vx.caps.program_status) return;
        const msg = clipUtf8(status.msg, self.msg_buf.len);
        if (self.sent and self.state == status.state and self.kind == status.kind and
            std.mem.eql(u8, self.msg_buf[0..self.msg_len], msg)) return;

        // A report replaces the whole record, so `app` goes out every time.
        vx.reportProgramStatus(writer, .{
            .state = status.state,
            .kind = status.kind,
            .app = "ziggity",
            .msg = if (msg.len > 0) msg else null,
        }) catch return;
        self.sent = true;
        self.state = status.state;
        self.kind = status.kind;
        @memcpy(self.msg_buf[0..msg.len], msg);
        self.msg_len = msg.len;
    }

    /// Remove ziggity's record on exit; the terminal would otherwise keep an
    /// `idle` or `error` one after the process is gone.
    fn clear(self: *StatusReporter, vx: *vaxis.Vaxis, writer: *std.Io.Writer) void {
        if (!self.sent) return;
        vx.clearProgramStatus(writer, null) catch {};
        self.sent = false;
    }
};

var status_reporter: StatusReporter = .{};

/// `text` cut to at most `max` bytes without splitting a UTF-8 sequence.
fn clipUtf8(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

test "clipUtf8 never splits a codepoint" {
    try std.testing.expectEqualStrings("abc", clipUtf8("abc", 8));
    try std.testing.expectEqualStrings("ab", clipUtf8("abc", 2));
    // "é" is two bytes; a cut landing inside it backs up to before it.
    try std.testing.expectEqualStrings("a", clipUtf8("aé", 2));
    try std.testing.expectEqualStrings("aé", clipUtf8("aéb", 3));
}

/// Backing context for `app.render_hook`, letting App repaint mid-handler so a
/// synchronous operation's "running" frame is visible before it blocks.
const RenderCtx = struct {
    vx: *vaxis.Vaxis,
    writer: *std.Io.Writer,
    app: *app_mod.App,
};

fn renderHook(ctx: *anyopaque) void {
    const rc: *RenderCtx = @ptrCast(@alignCast(ctx));
    renderAndFlush(rc.vx, rc.writer, rc.app) catch {};
}

/// Side-panel column width: `percent` of the total terminal width, scaling
/// proportionally with it. A small floor keeps the panel usable on narrow
/// terminals, and at least 20 columns are reserved for the main panel. There is
/// deliberately no fixed upper cap, so the side panels keep growing on wide
/// terminals instead of stalling at a maximum width.
fn sidePanelWidth(total: u16, percent: u8) u16 {
    const raw: u16 = @intCast((@as(u32, total) * percent) / 100);
    const main_floor: u16 = if (total > 20) total - 20 else total;
    // The 20-column minimum keeps the side panels usable, but it can exceed the
    // terminal when the whole width is under 20 (reachable now that the layout
    // renders down to 10 columns). Never return more than `total`, so the main
    // panel's `width - side_w` cannot underflow; the main panel is simply hidden
    // at those widths and the side panels take the full width.
    return @min(total, @max(@as(u16, 20), @min(raw, main_floor)));
}

/// Height of the stacked side section in portrait mode: `percent` of the body
/// height (the same knob as the landscape width), clamped to leave a few rows
/// for the main section below and keep the side section tall enough to frame the
/// Status panel plus a list.
fn sideSectionHeight(body_h: u16, percent: u8) u16 {
    const raw: u16 = @intCast((@as(u32, body_h) * percent) / 100);
    const lo: u16 = @min(body_h, 8);
    const hi: u16 = @max(lo, body_h -| 6);
    return std.math.clamp(raw, lo, hi);
}

const SidePanelHeights = struct { status: u16, files: u16, branches: u16, commits: u16, stash: u16 };

/// Side-panel sizing: the status panel is a fixed height; files,
/// branches and commits share the remaining space by weight (1 each); and the
/// stash panel is a small fixed height *unless it is focused*, in which case it
/// joins the weighted group. With the accordion (`expand_focused_side_panel`),
/// the focused list panel gets `expanded_weight` instead of 1, growing at the
/// others' expense. With `collapse_status`, the status panel shrinks to a single
/// title-bar row and its space flows to the lists. The returned heights always
/// sum to `body_h`.
fn sidePanelHeights(body_h: u16, focused: model.Focus, accordion: bool, expanded_weight: u16, extra_status_rows: u16, collapse_status: bool) SidePanelHeights {
    // The Status panel is normally up to 5 tall (3 content rows: repo, summary,
    // and one filter line). The Files, Branches and Commits panels can all be
    // filtered at once, so each active filter beyond the first gets its own row.
    // Collapsed (config `collapse_status`), it is a single title-bar row and its
    // filter rows are dropped, so the space flows to the list panels below.
    // Cap the Status height so the four list panels still get at least one row
    // each when the column is tiny (a stacked/narrow terminal), avoiding an
    // overflow past the body.
    const status_cap: u16 = body_h -| 4;
    const status_h: u16 = if (collapse_status) @min(@as(u16, 1), body_h) else @min(@min(body_h, 5 + extra_status_rows), @max(status_cap, 1));
    const stash_fixed: u16 = @min(body_h -| status_h, 3);
    const stash_focused = focused == .stash;

    // On a short column, the weight only changes the tall layout below
    // regardless of the accordion setting: the focused list panel takes the
    // remaining space and the others collapse to a fixed small size — a
    // framed 3 rows when moderately short, a title-only 1 row when very
    // short (the renderer draws a 1-2 row panel as a title bar).
    // This keeps the focused panel usable on a small terminal and lets a high
    // `expanded_side_panel_weight` actually make it dominate, instead of every
    // other panel's framed minimum capping it. Status keeps its own
    // fixed height. (`accordion` only affects the tall layout further down.)
    if (body_h < 28) {
        const squashed: u16 = if (body_h >= 21) 3 else 1;
        var sh = [4]u16{ squashed, squashed, squashed, squashed };
        const avail = body_h -| status_h;
        const focus_idx: ?usize = switch (focused) {
            .files => 0,
            .branches => 1,
            .commits => 2,
            .stash => 3,
            else => null,
        };
        if (focus_idx) |idx| {
            // The focused list panel gets everything the others don't.
            const taken = squashed * 3;
            sh[idx] = if (avail > taken) avail - taken else squashed;
        } else {
            // Focus is on Status or the Diff: no list panel expands, so let the
            // top one absorb the slack and keep the column filled.
            const taken = squashed * 4;
            if (avail > taken) sh[0] += avail - taken;
        }
        return .{ .status = status_h, .files = sh[0], .branches = sh[1], .commits = sh[2], .stash = sh[3] };
    }

    // Weights for files, branches, commits, stash. Stash stays fixed (weight 0)
    // unless it is the focused panel.
    var weights = [4]u16{ 1, 1, 1, if (stash_focused) @as(u16, 1) else 0 };
    if (accordion) {
        const ew: u16 = @max(1, expanded_weight);
        switch (focused) {
            .files => weights[0] = ew,
            .branches => weights[1] = ew,
            .commits => weights[2] = ew,
            .stash => weights[3] = ew,
            else => {},
        }
    }

    const reserved = status_h + (if (stash_focused) @as(u16, 0) else stash_fixed);
    const dynamic = body_h -| reserved;
    const total = weights[0] + weights[1] + weights[2] + weights[3];
    const unit = if (total > 0) dynamic / total else 0;
    var rem = if (total > 0) dynamic % total else 0;

    // The panels actually sharing `dynamic` (captured before the remainder loop
    // below zeroes their weights), and how many — for the minimum-height floor.
    const active = [4]bool{ weights[0] > 0, weights[1] > 0, weights[2] > 0, weights[3] > 0 };
    var active_count: u16 = 0;
    for (active) |a| active_count += @intFromBool(a);

    var h = [4]u16{ unit * weights[0], unit * weights[1], unit * weights[2], unit * weights[3] };
    // Hand out the integer-division remainder a row at a time, decrementing each
    // panel's weight as it takes one. Without the decrement the remainder is split
    // evenly, so a weight-1 panel keeps claiming rows alongside the focused one —
    // which on short terminals or high weights dilutes the accordion badly (the
    // unfocused panels stay fat, the focused one never reaches its weighted
    // share). Decrementing sends the bulk of the remainder to the heavy (focused)
    // panel, so proportions match the weights. Safe from an infinite loop:
    // `rem = dynamic % total < total`, i.e. strictly less than the panels'
    // combined remainder capacity.
    var i: usize = 0;
    while (rem > 0) : (i = (i + 1) % 4) {
        if (weights[i] > 0) {
            h[i] += 1;
            weights[i] -= 1;
            rem -= 1;
        }
    }

    // Minimum framed height (3 rows: the title-bearing top border, one content
    // row, and the bottom border) for every panel sharing the dynamic space. A
    // strongly weighted accordion can otherwise squeeze an unfocused panel below
    // what the renderer can draw — it drops the border and title and spills raw
    // content with no box. Move rows from the tallest panel (the focused one)
    // into any that fall short. Skipped when the column is too short to frame
    // them all (nothing we can do), leaving the proportional split as-is.
    const min_panel_h: u16 = 3;
    if (active_count > 0 and dynamic >= active_count * min_panel_h) {
        while (true) {
            // The shortest active panel still below the floor, if any.
            var poorest: ?usize = null;
            for (0..4) |j| {
                if (!active[j] or h[j] >= min_panel_h) continue;
                if (poorest == null or h[j] < h[poorest.?]) poorest = j;
            }
            const p = poorest orelse break;
            // Donate a row from the tallest active panel (kept at/above the floor).
            var richest: usize = p;
            for (0..4) |j| {
                if (active[j] and h[j] > h[richest]) richest = j;
            }
            if (richest == p or h[richest] <= min_panel_h) break; // no donor with surplus
            h[richest] -= 1;
            h[p] += 1;
        }
    }

    return .{
        .status = status_h,
        .files = h[0],
        .branches = h[1],
        .commits = h[2],
        .stash = if (stash_focused) h[3] else stash_fixed,
    };
}

/// Shorten a ref for the diffing title: a full hex SHA becomes its short hash,
/// names get a generous cap so a truncated branch name cannot masquerade as
/// the three-dot notation.
fn diffTitleRef(ref: []const u8) []const u8 {
    const is_sha = ref.len == 40 and for (ref) |ch| {
        if (!std.ascii.isHex(ch)) break false;
    } else true;
    return ref[0..@min(ref.len, @as(usize, if (is_sha) 8 else 40))];
}

fn render(vx: *vaxis.Vaxis, app: *app_mod.App) void {
    // Start a fresh grapheme arena for this frame: multibyte cells written below
    // reference it, and it must stay valid until vaxis flushes (which copies the
    // bytes into its own storage). See `grapheme_arena`.
    resetGraphemeArena();
    const root = vx.window();
    root.clear();
    root.hideCursor();

    // Only refuse to draw when there is genuinely no room for a framed panel.
    // Everything above this renders, squashing panels (and, on a narrow, tall
    // terminal, stacking them) to fit.
    if (root.width < 10 or root.height < 9) {
        _ = root.printSegment(.{ .text = "ziggity needs at least 10x9", .style = styles().warning }, .{
            .row_offset = 0,
            .col_offset = 0,
            .wrap = .none,
        });
        return;
    }

    // The footer wraps its hints onto extra rows when they overflow (see
    // `footer_hint_rows`). Its height is stable across navigation (sized to the
    // busiest panel, not the focused one), so only a resize reflows the body;
    // never let it take more than half the screen so the panels keep the majority.
    const footer_w = root.width -| 1; // the footer child is indented one column
    const bottom_h: u16 = @min(footerHeight(app, footer_w), @max(1, root.height / 2));
    const body_h = root.height - bottom_h;
    // Panel geometry. Landscape puts the side column beside the main panel;
    // portrait (a narrow, tall terminal) stacks the side section above it. Either
    // way: `pw` is each side panel's width, `side_body` the height the side panels
    // share, and `mx/my/mw/mh` the main panel's rectangle (mw == 0 hides it).
    // Screen mode `full` gives one section the whole body (the other is 0); `half`
    // just enlarges the focused side panel via the accordion.
    const portrait = app.usePortraitMode(root.width, root.height);
    var pw: u16 = undefined;
    var side_body: u16 = undefined;
    var mx: u16 = undefined;
    var my: u16 = undefined;
    var mw: u16 = undefined;
    var mh: u16 = undefined;
    if (portrait) {
        pw = root.width; // side panels span the full width, stacked
        if (app.mainFullscreen()) {
            side_body = 0;
            mx = 0;
            my = 0;
            mw = root.width;
            mh = body_h;
        } else if (app.sidePanelFullscreen()) {
            side_body = body_h;
            mx = 0;
            my = 0;
            mw = 0;
            mh = 0;
        } else {
            const sec = sideSectionHeight(body_h, app.config.side_panel_width_percent);
            side_body = sec;
            mx = 0;
            my = sec;
            mw = root.width;
            mh = body_h -| sec;
        }
    } else {
        const side_w = if (app.mainFullscreen())
            0
        else if (app.sidePanelFullscreen())
            root.width
        else
            sidePanelWidth(root.width, app.config.side_panel_width_percent);
        pw = side_w;
        side_body = body_h;
        mx = side_w;
        my = 0;
        mw = root.width -| side_w; // side_w is capped to the width; saturating is defensive
        mh = body_h;
    }

    var y: u16 = 0;
    const heights = sidePanelHeights(
        side_body,
        app.contentFocus(),
        app.accordionActive(),
        app.config.expanded_side_panel_weight,
        app.statusIndicatorRows() -| 1, // one indicator line fits the base height; the rest add a row each
        app.statusCollapsed(),
    );
    // Full mode on a side panel gives that one panel the whole side section; the
    // others collapse to nothing (their draw calls are height-guarded below).
    const fs: ?model.Focus = if (app.sidePanelFullscreen()) app.contentFocus() else null;
    const status_h = if (fs) |f| (if (f == .status) side_body else 0) else heights.status;
    const files_h = if (fs) |f| (if (f == .files) side_body else 0) else heights.files;
    const branches_h = if (fs) |f| (if (f == .branches) side_body else 0) else heights.branches;
    const commits_h = if (fs) |f| (if (f == .commits) side_body else 0) else heights.commits;
    const stash_h = if (fs) |f| (if (f == .stash) side_body else 0) else heights.stash;

    // Sync each list panel's view scroll to its visible height (inner = panel
    // height minus the border) before drawing: re-anchors to the selection if it
    // moved, leaves a wheel-scrolled view alone, and clamps to the content.
    app.syncListView(.files, files_h -| 2);
    app.syncListView(.branches, branches_h -| 2);
    app.syncListView(.commits, commits_h -| 2);
    app.syncListView(.stash, stash_h -| 2);

    // Capture panel hit-boxes for mouse handling.
    app.panel_rects = .{
        .{ .focus = .status, .x = 0, .y = 0, .w = pw, .h = status_h },
        .{ .focus = .files, .x = 0, .y = status_h, .w = pw, .h = files_h },
        .{ .focus = .branches, .x = 0, .y = status_h + files_h, .w = pw, .h = branches_h },
        .{ .focus = .commits, .x = 0, .y = status_h + files_h + branches_h, .w = pw, .h = commits_h },
        .{ .focus = .stash, .x = 0, .y = status_h + files_h + branches_h + commits_h, .w = pw, .h = stash_h },
        .{ .focus = .main, .x = mx, .y = my, .w = mw, .h = mh },
    };
    app.panel_rect_count = 6;

    if (!app.mainFullscreen()) {
        if (status_h > 0) {
            // `fs` (side-panel fullscreen on Status) always wants the full panel,
            // so the collapsed title bar only applies in the normal layout.
            if (fs == null and app.statusCollapsed())
                drawStatusTitleBar(root, 0, y, pw, app.focus == .status, app)
            else
                drawStatus(panel(root, 0, y, pw, status_h, "[1] Status", app.focus == .status, null), app);
        }
        y += status_h;
        if (files_h > 0) {
            const files_tabs = [_][]const u8{ "Files", "Worktrees", "Submodules" };
            // A filtered Files list carries the same yellow title hint as the
            // Commits/Branches panels. Esc clears the path filter (`/`) while the
            // panel is focused; a status-only filter shows just "(filtered)".
            const files_suffix = if (app.files_tab != .files or !app.anyFileFilterActive())
                ""
            else if (app.focus == .files and app.fileFilterActive())
                "(esc to cancel filter)"
            else
                "(filtered)";
            const w = tabbedPanel(root, 0, y, pw, files_h, 2, &files_tabs, @intFromEnum(app.files_tab), files_suffix, app.focus == .files, listScrollInfo(app, .files));
            beginListPan(app, .files);
            switch (app.files_tab) {
                .files => drawFiles(w, app),
                .worktrees => drawWorktrees(w, app),
                .submodules => drawSubmodules(w, app),
            }
            endListPan(app, .files, w.width);
        }
        y += files_h;
        if (branches_h > 0) {
            // Drilled into a branch's sub-commits / files: a plain descriptive title.
            // Otherwise the title is the tab strip (Local / Remotes / Tags / …).
            const branches_tabs = [_][]const u8{ "Local", "Remotes", "Tags" };
            const w = if (app.branch_commits_active) blk: {
                const t = if (app.branchFilesActive())
                    (if (patch_mod.branchFilesPatchCount(app) > 0)
                        (std.fmt.bufPrint(&app.branches_title_buf, "[3] Commit files (patch: {d}) (esc back)", .{patch_mod.branchFilesPatchCount(app)}) catch "[3] Commit files (esc back)")
                    else
                        "[3] Commit files  (space: add to patch) (esc back)")
                else
                    (std.fmt.bufPrint(&app.branches_title_buf, "[3] Commits ({s}) (esc back)", .{app.branch_commits_ref}) catch "[3] Commits (esc back)");
                break :blk panel(root, 0, y, pw, branches_h, t, app.focus == .branches, listScrollInfo(app, .branches));
            } else if (app.remoteDrillActive()) blk: {
                // Drilled into a remote's branches. A `/` name filter adds a
                // "(filtered)" hint, like the Local tab's.
                const hint: []const u8 = if (app.remote_branch_filter.len > 0) " (filtered)" else "";
                const t = std.fmt.bufPrint(&app.branches_title_buf, "[3] {s}{s} (esc back)", .{ app.remote_drill.?, hint }) catch "[3] Remote (esc back)";
                break :blk panel(root, 0, y, pw, branches_h, t, app.focus == .branches, listScrollInfo(app, .branches));
            } else blk: {
                // The Local tab's name filter (`/`) shows a title hint, mirroring
                // the Commits filter: a clear-hint while focused, else "(filtered)".
                const filtered = (app.branches_tab == .local and app.branch_filter.len > 0) or
                    (app.branches_tab == .tags and app.tag_filter.len > 0);
                const suffix = if (filtered)
                    (if (app.focus == .branches) "(esc to cancel filter)" else "(filtered)")
                else
                    "";
                break :blk tabbedPanel(root, 0, y, pw, branches_h, 3, &branches_tabs, @intFromEnum(app.branches_tab), suffix, app.focus == .branches, listScrollInfo(app, .branches));
            };
            beginListPan(app, .branches);
            drawBranches(w, app);
            endListPan(app, .branches, w.width);
        }
        y += branches_h;
        if (commits_h > 0) {
            const commits_tabs = [_][]const u8{ "Commits", "Reflog", "Divergence" };
            const w = if (app.mode == .rebase_plan) blk: {
                break :blk panel(root, 0, y, pw, commits_h, "[4] Interactive rebase (enter run, esc cancel)", app.focus == .commits, listScrollInfo(app, .commits));
            } else if (app.commitsFilesActive()) blk: {
                const t = if (patch_mod.commitFilesPatchCount(app) > 0)
                    (std.fmt.bufPrint(&app.commits_title_buf, "[4] Commit files (patch: {d}) (esc back)", .{patch_mod.commitFilesPatchCount(app)}) catch "[4] Commit files (esc back)")
                else
                    "[4] Commit files  (space: add to patch) (esc back)";
                break :blk panel(root, 0, y, pw, commits_h, t, app.focus == .commits, listScrollInfo(app, .commits));
            } else blk: {
                // When the Commits list is filtered (Commits tab only), the title
                // carries a yellow hint for clearing it (the filter value itself
                // is shown in the Status panel). Esc only clears the filter while
                // this panel is focused, so the hint reflects that.
                const suffix = if (app.commits_tab == .commits and app.git.hasLogFilter())
                    (if (app.focus == .commits) "(esc to cancel filter)" else "(filtered)")
                else
                    "";
                break :blk tabbedPanel(root, 0, y, pw, commits_h, 4, &commits_tabs, @intFromEnum(app.commits_tab), suffix, app.focus == .commits, listScrollInfo(app, .commits));
            };
            beginListPan(app, .commits);
            drawCommits(w, app);
            endListPan(app, .commits, w.width);
        }
        y += commits_h;
        if (stash_h > 0) {
            const w = panel(root, 0, y, pw, stash_h, "[5] Stash", app.focus == .stash, listScrollInfo(app, .stash));
            beginListPan(app, .stash);
            drawStash(w, app);
            endListPan(app, .stash, w.width);
        }
    }

    // The main/diff panel, unless a side panel is full-screen (mw == 0).
    if (mw > 0) {
    const main_title = if (app.staging_patch_mode)
        "Building patch (esc back)"
    else if (app.staging_active)
        (if (app.staging_staged_view) "Staging - staged" else "Staging - unstaged")
    else if (app.diff_base) |diff_ref| blk: {
        // git's own notation carries the whole state: the order around the
        // dots is the direction (left = the diff's "from"), and the dot count
        // is the mode (.. full difference, ... merge-base / only the selected
        // side's changes). Both sides show their real ref; "selected" only
        // appears when the cursor is somewhere without a diffable ref.
        const dots: []const u8 = if (app.diff_three_dot) "..." else "..";
        const base = diffTitleRef(diff_ref);
        const target: []const u8 = if (diffmode_mod.selectedRefForDiff(app)) |t| diffTitleRef(t) else "selected";
        break :blk (if (app.diff_reverse)
            std.fmt.bufPrint(&app.main_title_buf, "Diff [{s}{s}{s}]", .{ target, dots, base })
        else
            std.fmt.bufPrint(&app.main_title_buf, "Diff [{s}{s}{s}]", .{ base, dots, target })) catch "Diff [diffing]";
    }
    else if (app.contentFocus() == .branches and app.selectedBranchRefName() != null)
        // A selected branch/tag shows its commit graph, titled "Log".
        "Log"
    else if (app.focus == .main and app.contentFocus() == .files and app.files_tab == .files and app.selectedFile() != null)
        // Tabbed into a working-tree file's diff: advertise that <enter> opens
        // the stage/unstage view (the behaviour isn't otherwise discoverable).
        "Diff (enter to stage)"
    else
        "Diff";
    // Clamp the main panel's scroll to the current content (using the previous
    // frame's measured size) before drawing. Selecting a different item replaces
    // the preview without touching the scroll, so a scroll left over from a
    // longer/wider diff could otherwise skip past all of a shorter one and render
    // the panel blank.
    app.main_scroll = @min(app.main_scroll, app.maxMainScroll());
    app.main_hscroll = @min(app.main_hscroll, app.maxMainHScroll());
    if (app.staging_active and app.staging_split and !app.staging_patch_mode) {
        // Split staging view: two panes (Unstaged | Staged) fill the main area.
        drawStagingSplit(root, app, mx, my, mw, mh);
    } else {
        const scroll: ScrollInfo = .{ .len = app.mainContentLines(), .pos = app.main_scroll };
        // In the single-pane staging view, `[`/`]` switch the unstaged/staged
        // side, so show them as a highlighted tab strip.
        const wrap_tag: []const u8 = if (app.wrap_diff) "\u{21A9} wrap" else "";
        const title_shown = titleWithWrap(app, main_title, &main_title_wrap_buf);
        const main = if (app.staging_active and !app.staging_patch_mode) blk: {
            const staging_tabs = [_][]const u8{ "Unstaged", "Staged" };
            break :blk tabbedPanel(root, mx, my, mw, mh, null, &staging_tabs, @as(usize, if (app.staging_staged_view) 1 else 0), wrap_tag, app.focus == .main, scroll);
        } else if (app.diff_base != null) blk: {
            // Diffing mode: the title carries the whole state (base..selected),
            // so draw it in the warning colour — the same "a mode is active"
            // signal the commit-filter indicator uses.
            const frame = panelBorder(root, mx, my, mw, mh, app.focus == .main, scroll);
            if (mw >= 4 and mh >= 3)
                _ = drawTitleSpan(frame.raw, mw, 2, title_shown, styles().warning);
            break :blk frame.inner;
        } else panel(root, mx, my, mw, mh, title_shown, app.focus == .main, scroll);
        app.main_view_height = main.height;
        app.main_view_width = main.width;
        if (app.showAboutSplash()) drawAbout(main, app) else {
            refreshOnDiffChange(vx, app);
            drawDiff(main, app);
        }
    }
    drawUpdateBadge(root, mx, my, mw, app);
    }
    // Indent the footer by one column so it lines up with the panel content
    // (just inside the left `│` border) and clears the terminal's rounded
    // bottom-left corner, which would otherwise clip the first character.
    drawBottom(root.child(.{ .x_off = 1, .y_off = @intCast(body_h), .width = root.width -| 1, .height = bottom_h }), app);

    // Centered popups render on top of everything else.
    switch (app.mode) {
        .status_filter_menu => drawStatusFilterPopup(root, app),
        .menu => drawMenuPopup(root, app),
        .confirmation => drawConfirmPopup(root, app),
        .commit_prompt => drawCommitPopup(root, app),
        .text_prompt => drawTextPromptPopup(root, app),
        .credential_prompt => drawCredentialPopup(root, app),
        .command_log => drawCommandLogPopup(root, app),
        .help => drawHelpPopup(root, app),
        .operation => drawOperationPopup(root, app),
        .commit_graph => drawCommitGraphPopup(root, app),
        .recent_repos => drawRecentReposPopup(root, app),
        .conflict_resolve => drawConflicts(root, app),
        .pr_preview => drawPrPreviewPopup(root, app),
        .diff_review => {
            drawDiffReview(root, app);
            // A prompt raised from the review draws over it, so the boxed hunk
            // it is about stays in view.
            if (app.confirm_over_review) drawConfirmPopup(root, app);
        },
        else => {},
    }
}

/// Full-screen side-by-side review of the current diff (`|`), for reading and
/// for discarding a hunk (`d`). Fills the terminal so it reads as its own mode,
/// not a layout of the Diff panel.
/// Reuses the side-by-side renderer; too narrow to split, it falls back to the
/// unified view so the content is never lost.
fn drawDiffReview(root: vaxis.Window, app: *app_mod.App) void {
    const st = styles();
    const footer_row: u16 = root.height -| 1;
    const body_h: u16 = footer_row;
    // Paint over everything the normal layout drew (side panels, footer) so the
    // review reads as its own full-screen view rather than a panel on top.
    var clear_row: u16 = 0;
    while (clear_row < root.height) : (clear_row += 1) fillRow(root, clear_row, st.normal);
    const scroll: ScrollInfo = .{ .len = app.mainContentLines(), .pos = app.main_scroll };
    // Title carries the change count and which one the `J`/`K` cursor is on, since
    // the review has no message bar to report it. It must live in a module buffer
    // (not the stack): `panel` stores the title by reference until the frame flush.
    const base_title: []const u8 = if (app.currentDiffHunk()) |h|
        (std.fmt.bufPrint(&split_title_buf, "Side-by-side review (change {d}/{d})", .{ h + 1, app.reviewHunkLines().len }) catch "Side-by-side review")
    else
        "Side-by-side review";
    // Show the layout state in the header, like the wrap indicator: whole file
    // (`=` on) vs the default hunks-only, and soft-wrap (`^w`) when on.
    const full_tag: []const u8 = if (app.review_whole_file) "  \u{2261} full file" else "";
    const wrap_tag: []const u8 = if (app.wrap_diff) "  \u{21A9} wrap" else "";
    const title = std.fmt.bufPrint(&main_title_wrap_buf, "{s}{s}{s}", .{ base_title, full_tag, wrap_tag }) catch base_title;
    const main = panel(root, 0, 0, root.width, body_h, title, true, scroll);
    app.main_view_width = main.width;
    app.main_view_height = main.height;
    app.applyReviewPendingScroll(); // now that the view size is known
    app.main_scroll = @min(app.main_scroll, app.maxMainScroll());
    app.main_hscroll = @min(app.main_hscroll, app.maxMainHScroll());
    if (app.splitActive()) drawSideBySide(main, app) else drawDiffContent(main, app, app.activeMainText(), .main);
    // The hints after "J/K change" are conditional: "= whole file" when a single
    // file can be expanded, and "d discard hunk" only for uncommitted changes.
    const whole = if (app.reviewWholeFileAvailable())
        (if (app.review_whole_file) "  = hunks only" else "  = whole file")
    else
        "";
    const discard = if (app.reviewDiscardOffered()) "  d discard hunk" else "";
    const footer = std.fmt.bufPrint(&review_footer_buf, "  j/k scroll  J/K change  space refocus{s}{s}  ^w wrap  H/L pan  esc back  q quit", .{ whole, discard }) catch "  j/k scroll  J/K change  space refocus  ^w wrap  H/L pan  esc back  q quit";
    print(root, footer_row, 0, footer, st.bottom_accent);
}

/// Copy `line` into `buf`, replacing the first commit-node `*` (the one git draws
/// for the commit on this row, skipping ANSI escapes and the `|`/`/`/`\` pipes)
/// with the hollow HEAD glyph. Both are one column wide, so the swap keeps every
/// following cell's column and colour. Returns the original line when there is no
/// node or the marked line would not fit `buf`.
fn markHeadNode(line: []const u8, buf: []u8) []const u8 {
    const hollow = "\u{25CB}"; // ○, 3 bytes, one display column
    var in_esc = false;
    var star: ?usize = null;
    for (line, 0..) |c, i| {
        if (in_esc) {
            if (c == 'm') in_esc = false;
            continue;
        }
        if (c == 0x1b) {
            in_esc = true;
            continue;
        }
        if (c == '*') {
            star = i;
            break;
        }
    }
    const s = star orelse return line;
    if (line.len + hollow.len - 1 > buf.len) return line;
    @memcpy(buf[0..s], line[0..s]);
    @memcpy(buf[s..][0..hollow.len], hollow);
    @memcpy(buf[s + hollow.len ..][0 .. line.len - s - 1], line[s + 1 ..]);
    return buf[0 .. line.len + hollow.len - 1];
}

fn drawCommitGraphPopup(root: vaxis.Window, app: *app_mod.App) void {
    const st = styles();
    const w: u16 = root.width -| 4;
    const h: u16 = root.height -| 2;
    var title_buf: [96]u8 = undefined;
    const title = if (app.commit_graph_all)
        "Commit graph - all branches"
    else if (app.data.current_branch.len > 0)
        (std.fmt.bufPrint(&title_buf, "Commit graph - {s} (current branch)", .{app.data.current_branch}) catch "Commit graph - current branch")
    else
        "Commit graph - current branch (detached)";
    const win = popup(root, w, h, title, null);

    const footer_row: u16 = win.height -| 1;
    // `space reset` appears only when the cursor sits on a current-branch commit
    // (a valid `git reset` target); it is hidden on connector and off-branch rows.
    const footer = if (commitgraph_mod.cursorCommitIndex(app) != null)
        "j/k move  @ current  p parent  H/L pan  a all/current  y copy hash  enter go-to  space reset  esc close"
    else
        "j/k move  @ current  p parent  H/L pan  a all/current  y copy hash  enter go-to  esc close";
    print(win, footer_row, 0, footer, st.bottom_accent);

    if (app.commit_graph_loading or app.commit_graph == null) {
        var sbuf: [48]u8 = undefined;
        const msg = std.fmt.bufPrint(&sbuf, "{s} loading graph...", .{spinnerGlyph(app.spinner_frame)}) catch "loading graph...";
        print(win, win.height / 2, 1, msg, st.muted);
        return;
    }

    const graph = app.commit_graph.?;
    const plain = app.commit_graph_plain orelse graph;
    const avail: usize = footer_row; // content rows above the footer
    if (avail == 0) return;

    app.commit_graph_view_h = @intCast(avail);
    const max_scroll = app.commit_graph_lines -| avail;
    // On open / scope toggle, center the cursor row once. Otherwise leave the
    // scroll where the user (keyboard or wheel) put it.
    if (app.commit_graph_recenter) {
        app.commit_graph_scroll = if (app.commit_graph_sel > avail / 2) app.commit_graph_sel - avail / 2 else 0;
        app.commit_graph_recenter = false;
    }
    if (app.commit_graph_scroll > max_scroll) app.commit_graph_scroll = max_scroll;

    // Clamp the horizontal pan to the widest line.
    const content_w: usize = win.width;
    const max_hscroll: u16 = @intCast(app.commit_graph_max_width -| content_w);
    if (app.commit_graph_hscroll > max_hscroll) app.commit_graph_hscroll = max_hscroll;
    const h_off = app.commit_graph_hscroll;

    // Register the visible rows (ANSI-stripped) for mouse selection/copy.
    const px0: u16 = (root.width - w) / 2;
    const py0: u16 = (root.height - h) / 2;
    app.beginDialogGrid(px0 + 1, py0 + 1, footer_row);

    // Jump to the first visible row via the cached line index for both the
    // colored graph and the plain text, instead of re-splitting from the top and
    // skipping `commit_graph_scroll` rows every frame (O(scroll)).
    const goffs = app_mod.lineOffsets(app.allocator, graph);
    const poffs = app_mod.lineOffsets(app.allocator, plain);
    var row: u16 = 0;
    var head_buf: [1024]u8 = undefined;
    var idx: usize = app.commit_graph_scroll;
    while (idx < goffs.len) : (idx += 1) {
        if (row >= footer_row) break;
        const gstart = goffs[idx];
        const line = graph[gstart .. std.mem.indexOfScalarPos(u8, graph, gstart, '\n') orelse graph.len];
        const pline = if (idx < poffs.len)
            plain[poffs[idx] .. std.mem.indexOfScalarPos(u8, plain, poffs[idx], '\n') orelse plain.len]
        else
            "";
        const selected = idx == app.commit_graph_sel;
        var base = st.normal;
        if (selected) {
            applySel(&base, .active);
            fillRow(win, row, base);
        }
        app.setDialogRow(row, pline);
        const sel = app.dialogRowSelection(row);
        const lo: u16 = if (sel) |s| s.lo else 0;
        const hi: u16 = if (sel) |s| s.hi else 0;
        // The graph carries git's own ANSI colours; printAnsi renders them over
        // the (possibly selected) background, with the drag-selection span lit
        // and the horizontal pan applied. On HEAD's row the node glyph is swapped
        // to the hollow marker (same width, so columns and colour are preserved).
        const draw_line = if (app.commit_graph_head_row == idx) markHeadNode(line, &head_buf) else line;
        printAnsiRefBadged(win, row, draw_line, base, lo, hi, h_off);
        row += 1;
    }
    drawScrollbarRange(root, px0 + w - 1, py0 + 1, avail, app.commit_graph_lines, app.commit_graph_scroll, true);
}

fn drawRecentReposPopup(root: vaxis.Window, app: *app_mod.App) void {
    const st = styles();
    const rows_n = app.recent_rows.len;
    // Size to content, capped to the screen. `popup` adds a border, so the height
    // arg is inner-content-height + 2; inner height holds the rows plus the footer.
    const min_w: usize = 56; // keep the footer hint readable
    const w: u16 = @intCast(@min(@as(usize, root.width -| 4), @max(min_w, app.recent_max_width + 4)));
    const h: u16 = @intCast(@min(@as(usize, root.height -| 2), rows_n + 3));
    const win = popup(root, w, h, "Recent repositories", null);

    const footer_row: u16 = win.height -| 1;
    print(win, footer_row, 0, "j/k move  H/L pan  enter switch  d remove  esc close", st.bottom_accent);

    const avail: usize = footer_row; // content rows above the footer
    if (avail == 0) return;
    app.recent_view_h = @intCast(avail);

    const max_scroll = rows_n -| avail;
    if (app.recent_scroll > max_scroll) app.recent_scroll = max_scroll;

    // Clamp the horizontal pan to the widest row.
    const content_w: usize = win.width;
    const max_hscroll: u16 = @intCast(app.recent_max_width -| content_w);
    if (app.recent_hscroll > max_hscroll) app.recent_hscroll = max_hscroll;
    const h_off = app.recent_hscroll;

    // Register the visible rows for mouse selection/copy and click-to-select.
    const px0: u16 = (root.width - w) / 2;
    const py0: u16 = (root.height - h) / 2;
    app.beginDialogGrid(px0 + 1, py0 + 1, footer_row);

    var row: u16 = 0;
    var idx: usize = app.recent_scroll;
    while (idx < rows_n) : (idx += 1) {
        if (row >= footer_row) break;
        const line = app.recent_rows[idx];
        const selected = idx == app.recent_sel;
        var base = st.normal;
        if (selected) {
            applySel(&base, .active);
            fillRow(win, row, base);
        }
        app.setDialogRow(row, line);
        const sel = app.dialogRowSelection(row);
        const lo: u16 = if (sel) |s| s.lo else 0;
        const hi: u16 = if (sel) |s| s.hi else 0;
        printAnsi(win, row, line, base, lo, hi, h_off);
        row += 1;
    }
    drawScrollbarRange(root, px0 + w - 1, py0 + 1, avail, rows_n, app.recent_scroll, true);
}

fn drawConflicts(root: vaxis.Window, app: *app_mod.App) void {
    const st = styles();
    const w: u16 = root.width -| 4;
    const h: u16 = root.height -| 2;
    var title_buf: [256]u8 = undefined;
    const title = std.fmt.bufPrint(&title_buf, "Resolve conflicts - {s}  ({d}/{d})", .{
        app.conflict_path,
        @min(app.conflict_index + 1, app.conflicts.len),
        app.conflicts.len,
    }) catch "Resolve conflicts";
    const win = popup(root, w, h, title, null);

    const footer_row: u16 = win.height -| 1;
    print(win, footer_row, 0, "j/k next/prev conflict  o ours  t theirs  b/B both (ours/theirs first)  u undo  esc back", st.bottom_accent);

    const avail: usize = footer_row; // content rows above the footer
    if (avail == 0 or app.conflicts.len == 0) return;

    const content = app.conflict_content;
    const idx = @min(app.conflict_index, app.conflicts.len - 1);
    const cur = app.conflicts[idx];

    // Total line count, matching conflicts.zig's line addressing (a trailing
    // newline does not create an extra empty line).
    var total: usize = 0;
    {
        var p: usize = 0;
        while (p < content.len) : (total += 1) {
            const nl = std.mem.indexOfScalarPos(u8, content, p, '\n');
            p = if (nl) |n| n + 1 else content.len;
        }
    }
    if (total == 0) return;

    // Centre the viewport on the current conflict block.
    const block_h = cur.end - cur.start + 1;
    const center = cur.start + block_h / 2;
    var scroll: usize = if (center > avail / 2) center - avail / 2 else 0;
    const max_scroll = total -| avail;
    if (scroll > max_scroll) scroll = max_scroll;

    // Line-number gutter sized to the largest line number.
    var gutter: u16 = 2;
    {
        var v = total;
        var digits: u16 = 0;
        while (v > 0) : (v /= 10) digits += 1;
        gutter = @max(digits, 1) + 1; // number + one padding space
    }

    const ours_end = cur.ancestor orelse cur.target;
    var line_no: usize = 0;
    var p: usize = 0;
    var row: u16 = 0;
    while (p < content.len and row < footer_row) : (line_no += 1) {
        const nl = std.mem.indexOfScalarPos(u8, content, p, '\n');
        const line_end = if (nl) |n| n else content.len;
        const next = if (nl) |n| n + 1 else content.len;
        defer p = next;
        if (line_no < scroll) continue;
        var text = content[p..line_end];
        if (text.len > 0 and text[text.len - 1] == '\r') text = text[0 .. text.len - 1];

        const in_block = line_no >= cur.start and line_no <= cur.end;
        const is_marker = conflicts_mod.isMarkerLine(text);

        var base = st.normal;
        if (in_block) {
            // A subtle fill (the dim, unfocused-selection colour) rather than the
            // strong cursor colour: the active block can be large, and its ours
            // (green) / theirs (red) text has to stay readable over it (issue #28).
            // The accent gutter, bold markers and ours/theirs labels still mark
            // it clearly as the active conflict.
            applySel(&base, .inactive);
            fillRow(win, row, base);
        }

        // Right-aligned 1-based line number in the gutter — accent + bold for the
        // active conflict's lines (over its highlight background), muted elsewhere.
        var num_buf: [16]u8 = undefined;
        const num = std.fmt.bufPrint(&num_buf, "{d}", .{line_no + 1}) catch "";
        const num_col: u16 = gutter -| 1 -| @as(u16, @intCast(num.len));
        var gutter_style = if (in_block) base else st.muted;
        if (in_block) {
            gutter_style.fg = st.bottom_accent.fg;
            gutter_style.bold = true;
        }
        print(win, row, num_col, num, gutter_style);

        var line_style = base;
        if (is_marker) {
            line_style.fg = st.warning.fg;
            line_style.bold = true;
        } else if (in_block) {
            // Tint ours green and theirs red within the active block; the diff3
            // base region keeps the default colour.
            if (line_no > cur.start and line_no < ours_end) {
                line_style.fg = st.added.fg;
            } else if (line_no > cur.target and line_no < cur.end) {
                line_style.fg = st.removed.fg;
            }
        }
        print(win, row, gutter, text, line_style);

        // On the active conflict's outer markers, name which side is ours and
        // which is theirs (tinted to match the body lines they head), so there
        // is no need to recall that `<<<<<<< HEAD` is ours. VS Code marks the
        // same split with its "Current"/"Incoming" labels.
        if (in_block and is_marker and (line_no == cur.start or line_no == cur.end)) {
            const is_ours = line_no == cur.start;
            var lbl_style = base;
            lbl_style.fg = if (is_ours) st.added.fg else st.removed.fg;
            lbl_style.bold = true;
            const lbl: []const u8 = if (is_ours) "\u{25C0} ours (o)" else "\u{25C0} theirs (t)";
            const lbl_col = gutter + @as(u16, @intCast(text.len)) + 2;
            if (lbl_col < win.width) print(win, row, lbl_col, lbl, lbl_style);
        }
        row += 1;
    }

    drawScrollbarRange(root, (root.width - w) / 2 + w - 1, (root.height - h) / 2 + 1, avail, total, scroll, true);
}

const help_lines = [_][]const u8{
    "Global",
    "  q, ctrl+c      quit",
    "  R              refresh",
    "  1-5            jump to a panel; press again to cycle that panel's tabs",
    "  u              in the Status panel, check for a newer ziggity release",
    "  h, left        focus the panel on the left",
    "  l, right       focus the panel on the right",
    "  j, down        move the selection down",
    "  k, up          move the selection up",
    "  tab            focus the Diff panel (tab again returns)",
    "  H, shift+left    scroll the focused panel left (long rows)",
    "  L, shift+right   scroll the focused panel right (long rows)",
    "  ctrl+w         wrap long lines in the diff panels instead of scrolling",
    "  |              open the full-screen side-by-side review of the diff",
    "                 (read-only: j/k scroll, J/K next/prev change, ^w wrap,",
    "                 H/L pan, esc back)",
    "  [              previous tab (or staging side)",
    "  ]              next tab (or staging side)",
    "  enter          inspect the selection in the main panel",
    "  esc            go back or cancel",
    "  z              maximize the Diff panel to full screen (z or esc exits)",
    "  + / _          cycle the focused side panel's size: normal, half, full",
    "  @              command log",
    "  ?              this help",
    "  ctrl+z         undo the last operation (reflog reset)",
    "  ctrl+r         switch to a recently opened repository",
    "  y              copy the selected item to the clipboard: file path, commit",
    "                 hash, branch, tag, stash ref or the whole diff, depending",
    "                 on the focused panel",
    "  o              open the commit/branch on its host (GitHub/GitLab/Codeberg)",
    "  W              mark the selected ref as the diff base (the marked row",
    "                 shows a diamond), then select any other ref to compare. W",
    "                 again opens the options: invert the direction, switch the",
    "                 dots, or exit. The Diff title shows the state: base..selected",
    "                 is the full difference, base...selected only the selected",
    "                 side's changes since diverging (the pull-request view).",
    "                 Branches default to three dots, commits and tags to two.",
    "  f              fetch (async)",
    "  p              pull (async; pull_mode = menu asks merge/rebase/ff-only)",
    "  P              push (async)",
    "  m              merge/rebase actions during an operation (continue,",
    "                 amend+continue, abort) - available from any panel",
    "  mouse drag     select text in the Diff panel (auto-copies on release)",
    "",
    "Range select  (multi-selection in list panels)",
    "  v              toggle a sticky range anchored at the cursor",
    "  shift+up       extend the range up",
    "  shift+down     extend the range down",
    "  *              in Commits, select every commit unique to the branch",
    "  esc            cancel the range",
    "                 The action key then acts on every selected row: stage,",
    "                 discard or edit files; drop, squash, fixup, edit, move,",
    "                 revert or copy commits; delete branches or tags; drop",
    "                 stashes; toggle commit files into the patch.",
    "",
    "Files  (tabs: Files, Worktrees, Submodules — [ and ] switch)",
    "  space          stage or unstage (whole dir in tree view)",
    "  a              stage or unstage all",
    "  c              commit",
    "  w              commit with --no-verify (skip hooks)",
    "  A              amend the last commit",
    "  e              open the file in your editor",
    "  i              ignore (.gitignore) or exclude (.git/info/exclude) the file",
    "  y              copy the file path to the clipboard",
    "  ctrl+f         make a fixup! for the staged change's base commit",
    "  d              discard menu",
    "  D              discard all",
    "  s              stash menu (all, +untracked, staged, file, keep-changes);",
    "                 asks for an optional message (empty = git's default name)",
    "  /              filter by path",
    "  ctrl+b         status filter",
    "  `              toggle the directory tree",
    "  enter          open the hunk/line staging view (a conflicted file opens",
    "                 the per-conflict resolver: j/k between conflicts, o/t pick",
    "                 ours/theirs, b/B both with ours/theirs first, u undo)",
    "  space          on a conflicted file: resolve menu (block by block, take",
    "                 ours/theirs, edit in your editor, or mark it resolved). Editing",
    "                 stages the file automatically once the markers are gone",
    "",
    "Worktrees tab",
    "  space, enter   switch into the worktree",
    "  n              new worktree",
    "  o              open it in your editor",
    "  d              remove the worktree",
    "",
    "Submodules tab",
    "  enter          enter the submodule",
    "  space          update it",
    "  n              add a submodule",
    "  e              edit its URL",
    "  d              remove it",
    "  b              bulk actions",
    "                 (inside a worktree or submodule, esc walks back out to",
    "                 the parent repo)",
    "",
    "Staging view",
    "  j, k           move by line",
    "  J, shift+down  jump to the next hunk",
    "  K, shift+up    jump to the previous hunk",
    "  v              toggle range selection",
    "  space          stage/unstage the line(s); on a @@ header the whole hunk",
    "  d              discard the line(s)/hunk (same selection as space); on the",
    "                 staged side it drops the change from the index too",
    "  [              switch to the unstaged side",
    "  ]              switch to the staged side",
    "  \\              toggle split view (unstaged | staged)",
    "  c              commit the staged changes",
    "  A              amend the staged changes",
    "  e              open the file in your editor",
    "",
    "Branches  (tabs: Local, Remotes, Tags)",
    "  /              filter branches by name (Local; esc clears)",
    "  space          checkout the selected branch",
    "  c              checkout by name (type a branch/ref; \"-\" = previous)",
    "  n              new branch (new tag on the Tags tab)",
    "  R              rename the branch",
    "  w              create a worktree at the selected ref",
    "  d              delete the branch or tag",
    "  M              merge into the current branch",
    "  r              rebase onto the selected branch",
    "  f              fast-forward the selected branch",
    "  g              reset the current branch to the selected one",
    "  F              force-checkout (discards changes)",
    "  T              tag the branch",
    "  N              move commits onto a new branch",
    "  G              open the branch's pull/merge request, else the new-PR page",
    "  y              copy the branch / tag / remote name (the commit hash in a",
    "                 branch's commit drill)",
    "  V              paste copied commits onto the selected branch (cherry-pick;",
    "                 a non-current branch is checked out first). Shown on the",
    "                 Local tab once commits are copied",
    "  s              branch sort menu",
    "",
    "Remotes tab — the remotes list",
    "  enter, space   view the remote's branches",
    "  n              add a remote",
    "  e              edit it (rename and URL)",
    "  d              remove the remote",
    "  f              fetch this remote",
    "",
    "Remotes tab — inside a remote's branches",
    "  space          checkout",
    "  n              new local branch from it",
    "  M              merge",
    "  r              rebase",
    "  g              reset",
    "  u              set upstream",
    "  d              delete the remote branch",
    "  y              copy the remote branch name",
    "  esc            back to the remotes list",
    "",
    "Tags tab",
    "  space          checkout the tag (detached HEAD)",
    "  n              new tag (empty message = lightweight, a message =",
    "                 annotated; overwriting prompts to force)",
    "  P              push the tag to a remote",
    "  g              reset menu (soft, mixed, hard) onto the tag",
    "  d              delete menu (local, remote, both)",
    "  y              copy the tag name",
    "",
    "Inside a branch's commits (enter on a branch, Local or Remotes tab)",
    "  enter          view the selected commit's changed files",
    "  c              copy the commit for cherry-pick (works across branches)",
    "  V              paste menu: cherry-pick onto HEAD, edit the message, or",
    "                 apply without committing (--no-commit)",
    "  C              clear the cherry-pick copy selection",
    "  y              copy the commit's short hash",
    "  esc            back to the branch list",
    "",
    "Commits  (tabs: Commits, Reflog, Divergence)",
    "  enter          view the commit's changed files",
    "  space          checkout the commit (detached HEAD)",
    "  n              new branch at the commit",
    "  N              move the branch's commits onto a new branch (needs upstream)",
    "  a              change the commit's author (reset to you, or set one)",
    "  T              create a tag at the commit (name, then message)",
    "  g              reset menu",
    "  t              revert the commit",
    "  x              verify the commit's GPG signature (result in a dialog)",
    "  c              copy the commit (for cherry-pick)",
    "  V              paste menu: cherry-pick onto HEAD, edit the message, or",
    "                 apply without committing (--no-commit)",
    "  C              clear the cherry-pick copy selection",
    "  y              copy menu: commit hash, subject or author",
    "  d              drop the commit (confirms; merge commits handled specially)",
    "  s              squash down (confirms first)",
    "  f              fixup down — menu: plain, or keep this message",
    "  e              edit — stop the rebase at this commit",
    "  r              reword the commit message",
    "  F              menu: mark staged changes as a fixup!/amend! for this commit",
    "  S              autosquash — menu: above selected, or down to a branch",
    "  B              mark a base, then rebase a branch onto it",
    "  G              open the branch's pull/merge request, else the new-PR page",
    "  /              filter the log by message, author or path (esc clears)",
    "  b              bisect menu (start, then mark good/bad/skip/reset)",
    "  ctrl+p         custom patch menu (apply, remove from commit, reset)",
    "  ctrl+j         move the commit down",
    "  ctrl+k         move the commit up",
    "  ctrl+l         commit graph viewer — the current branch and its upstream",
    "                 (so incoming commits show); a toggles all branches, @ jumps",
    "                 to the current commit (HEAD). Its own keys show in its footer.",
    "  i              interactive rebase — a plan editor for the commits down",
    "                 to the selected one. p/d/s/f/e mark pick/drop/squash/",
    "                 fixup/edit; v or shift+arrows select a range; ctrl+j and",
    "                 ctrl+k reorder; enter runs it, esc cancels.",
    "                 In a commit's file list: space toggles a whole file into",
    "                 the patch, enter opens the file to pick lines, e opens",
    "                 the editor, d discards the file's changes from the commit.",
    "                 Reflog tab — recovery view of where HEAD has been: space",
    "                 checkout (detached), g reset HEAD to it, n new branch,",
    "                 c/V copy and paste, o browser, W diff. History-rewriting",
    "                 keys do not apply to reflog entries.",
    "                 Divergence tab — the current branch vs its upstream: \u{2191}",
    "                 (ahead, your local commits to push) and \u{2193} (behind,",
    "                 incoming commits to pull). A read-only view: checkout,",
    "                 new branch, copy/paste and W diff work; history-rewriting",
    "                 and HEAD-moving keys are disabled.",
    "",
    "Stash",
    "  space          apply the stash",
    "  g              pop the stash",
    "  d              drop the stash",
    "  r              rename the selected stash",
    "  w              write the stash's diff to stash-<n>.patch (repo root)",
    "  y              copy the stash ref (stash@{n})",
    "",
    "Operations",
    "  git actions    succeed silently (summary in the bottom bar); only",
    "                 failures pop a dialog (enter dismisses, up/down scroll).",
    "                 Config: result_dialog = on_error | always | never",
    "  slow actions   merge, rebase, bisect, fast-forward and patch run in the",
    "                 background (spinner in Status); navigation stays live",
    "                 while they run, but other actions wait until they finish",
    "  network        fetch, pull and push run in the background (status shows",
    "                 in the bottom bar)",
};

/// One highlighted occurrence of the help search query: which wrapped row it is
/// on, and the byte column and length within that row (help text is ASCII, so a
/// byte column is a screen column).
const HelpMatch = struct { row: usize, col: u16, len: u16 };

fn drawHelpPopup(root: vaxis.Window, app: *app_mod.App) void {
    const st = styles();

    const query = app.help_search_buffer.items;
    // The search only lights up once it has enough characters, so a single stray
    // key does not flood the page.
    const search_live = query.len >= app_mod.help_search_min;

    // Size the popup to the longest line so nothing is cut on a wide terminal;
    // cap at the screen width and wrap any still-too-long line as a fallback.
    var longest: usize = 0;
    for (help_lines) |line| longest = @max(longest, line.len);
    const w: u16 = @intCast(@min(@as(usize, root.width -| 2), longest + 4));
    const content_w: u16 = w -| 2;

    const HelpLine = struct { text: []const u8, header: bool, focus: bool };
    var wrapped: [512]HelpLine = undefined;
    var sources: [wrapped.len][]const u8 = undefined; // the help line each row was wrapped from
    var total: usize = 0;
    // The first wrapped-line index of the section matching the current context,
    // so the dialog can open scrolled to it. A search turns it off (the view
    // follows the current match instead).
    var focus_start: ?usize = null;
    const want = if (search_live) null else app.help_focus_header;
    for (help_lines) |line| {
        // Section headers have no leading indent; their wrapped parts keep the style.
        const header = line.len > 0 and line[0] != ' ';
        if (line.len == 0) {
            if (total < wrapped.len) {
                wrapped[total] = .{ .text = "", .header = false, .focus = false };
                sources[total] = "";
                total += 1;
            }
            continue;
        }
        const is_focus = header and focus_start == null and
            want != null and std.mem.startsWith(u8, line, want.?);
        var segs: [8][]const u8 = undefined;
        const n = wrapText(line, content_w, &segs);
        for (segs[0..n]) |s| {
            if (total >= wrapped.len) break;
            if (is_focus and focus_start == null) focus_start = total;
            wrapped[total] = .{ .text = s, .header = header, .focus = is_focus };
            sources[total] = line;
            total += 1;
        }
    }

    // Find every occurrence of the query across the wrapped rows, in reading
    // order, so `n`/`N` step through them. The renderer owns the count so the
    // key handler can wrap without re-scanning.
    var matches: [256]HelpMatch = undefined;
    var match_count: usize = 0;
    if (search_live) {
        for (wrapped[0..total], 0..) |wl, ri| {
            var from: usize = 0;
            while (textmatch.findSmart(wl.text, query, from)) |off| {
                if (match_count >= matches.len) break;
                matches[match_count] = .{ .row = ri, .col = @intCast(off), .len = @intCast(query.len) };
                match_count += 1;
                from = off + query.len;
            }
            if (match_count >= matches.len) break;
        }
    }
    app.help_search_total = match_count;
    app.help_search_match = if (match_count == 0) 0 else app.help_search_match % match_count;

    // The last two inner rows are a separator rule and the `/` search footer, so
    // the scrollable content gets two rows less.
    const h: u16 = @intCast(@min(@as(usize, root.height -| 1), total + 4));
    const inner_h: u16 = h -| 2; // rows inside the border
    const content_rows: u16 = inner_h -| 2; // last two rows: separator + footer
    const sep_row: u16 = inner_h -| 2;
    const foot_row: u16 = inner_h -| 1;
    const max_scroll = if (total > content_rows) total - content_rows else 0;
    app.help_max_scroll = max_scroll;

    // One-shot: on open (no search) jump to the context section; while searching
    // keep the current match in view.
    if (search_live and app.help_search_scroll_to_match) {
        if (match_count > 0) {
            const target = matches[app.help_search_match].row;
            if (target < app.help_scroll)
                app.help_scroll = target
            else if (content_rows > 0 and target >= app.help_scroll + content_rows)
                app.help_scroll = target - content_rows + 1;
        }
        app.help_search_scroll_to_match = false;
    } else if (app.help_scroll_to_focus) {
        if (focus_start) |fs| app.help_scroll = @min(fs, max_scroll);
        app.help_scroll_to_focus = false;
    }
    app.help_scroll = @min(app.help_scroll, max_scroll);

    const win = popup(root, w, h, "Keybindings", .{ .len = total, .pos = app.help_scroll });

    const px0: u16 = (root.width - w) / 2;
    const py0: u16 = (root.height - h) / 2;
    app.beginDialogGrid(px0 + 1, py0 + 1, content_rows);

    const focus_style: vaxis.Style = .{
        .fg = .{ .index = ui_theme.accent },
        .bg = .{ .index = ui_theme.selected_bg },
        .bold = true,
    };
    const key_style: vaxis.Style = .{ .fg = .{ .index = ui_theme.footer_key }, .bold = true };
    // Search highlight: black on yellow for every match, black on green for the
    // current one, so the match you are on stands out from the rest.
    const match_style: vaxis.Style = .{ .fg = .{ .index = 0 }, .bg = .{ .index = ui_theme.warning }, .bold = true };
    const cur_match_style: vaxis.Style = .{ .fg = .{ .index = 0 }, .bg = .{ .index = ui_theme.active }, .bold = true };

    const start = @min(app.help_scroll, max_scroll);
    {
        // Every line's text, so a drag-selection survives the wheel (see
        // drawPrPreviewPopup).
        var texts: [wrapped.len][]const u8 = undefined;
        for (wrapped[0..total], texts[0..total]) |wl, *t| t.* = wl.text;
        app.setDialogBody(0, content_rows, start, texts[0..total], .{ .each = sources[0..total] });
    }
    var row: u16 = 0;
    for (wrapped[start..total], start..) |wl, abs| {
        if (row >= content_rows) break;
        if (wl.focus) {
            fillRow(win, row, focus_style);
            drawDialogRow(win, app, row, wl.text, focus_style);
            _ = printGlyph(win, row, win.width -| 2, glyph_focus_pointer, focus_style);
        } else {
            drawDialogRow(win, app, row, wl.text, if (wl.header) st.bottom_accent else st.normal);
            if (!wl.header and app.dialogRowSelection(row) == null) {
                if (helpKeyEnd(wl.text)) |end| print(win, row, 2, wl.text[2..end], key_style);
            }
        }
        // Paint the search hits on this row over whatever was drawn.
        if (search_live) {
            const pad = app.currentHelpBouncePad();
            for (matches[0..match_count], 0..) |m, mi| {
                if (m.row != abs) continue;
                if (mi == app.help_search_match) {
                    // The current match pops: grow the highlight by `pad` cells on
                    // each side. Draw the real characters where the line has them,
                    // then fill any overrun past the line's end with highlighted
                    // spaces, so the box grows the same amount on the right as on
                    // the left instead of being cut off at a short line's end.
                    const lo: u16 = m.col -| pad;
                    const want_hi: u16 = @intCast(@min(@as(usize, m.col) + m.len + pad, @as(usize, win.width)));
                    const text_hi: u16 = @intCast(@min(@as(usize, want_hi), wl.text.len));
                    if (text_hi > lo) print(win, row, lo, wl.text[lo..text_hi], cur_match_style);
                    var c: u16 = text_hi;
                    while (c < want_hi) : (c += 1) print(win, row, c, " ", cur_match_style);
                } else {
                    print(win, row, m.col, wl.text[m.col .. m.col + m.len], match_style);
                }
            }
        }
        row += 1;
    }

    // A subtle rule separates the list from the search footer below it.
    const rule_style: vaxis.Style = .{ .fg = .{ .index = ui_theme.inactive_border } };
    var rc: u16 = 0;
    while (rc < win.width) : (rc += 1) _ = printGlyph(win, sep_row, rc, "─", rule_style);

    drawHelpFooter(win, app, foot_row, match_count);
}

/// The footer row of the help popup: a search bar with the `/` prompt, the live
/// query (and a cursor while typing), the match position, and the keys to move
/// between matches. Styled like the app's bottom hint bar (keys bright, labels
/// dim) on a black strip, so it reads as a distinct toolbar under the list.
fn drawHelpFooter(win: vaxis.Window, app: *app_mod.App, foot_row: u16, match_count: usize) void {
    const st = styles();
    const black: vaxis.Color = .{ .index = 0 };
    const bar: vaxis.Style = .{ .bg = black };
    const prompt_st: vaxis.Style = .{ .fg = .{ .index = ui_theme.accent }, .bg = black, .bold = true };
    const query_st: vaxis.Style = .{ .fg = .{ .index = 15 }, .bg = black, .bold = true };
    const caret_st: vaxis.Style = .{ .fg = black, .bg = .{ .index = 15 } }; // solid block cursor
    const count_st: vaxis.Style = .{ .fg = .{ .index = ui_theme.accent }, .bg = black, .bold = true };
    const dim_st: vaxis.Style = .{ .fg = .{ .index = ui_theme.footer }, .bg = black };
    const muted_st: vaxis.Style = .{ .fg = .{ .index = ui_theme.muted }, .bg = black };
    const warn_st: vaxis.Style = .{ .fg = .{ .index = ui_theme.warning }, .bg = black, .bold = true };
    fillRow(win, foot_row, bar);

    const q = app.help_search_buffer.items;
    var col: u16 = 2;

    // Idle (not in search mode yet): show the `/` key and advertise the search,
    // without the prompt arrow.
    if (q.len == 0 and !app.help_searching) {
        col = printSpan(win, foot_row, col, "/", prompt_st);
        col = printSpan(win, foot_row, col, " search keybindings", dim_st);
        drawHints(win, foot_row, col + 3, "j/k scroll  esc close", st.hint_key, st.hint_desc);
        return;
    }

    // Search mode (entered with `/`): a right-pointing arrow leads the query —
    // the mirror of the ◀ used elsewhere, so it is covered by the same font.
    col = printGlyph(win, foot_row, col, glyph_prompt, prompt_st);
    col = printSpan(win, foot_row, col, " ", bar);
    if (q.len > 0) col = printSpan(win, foot_row, col, q, query_st);
    if (app.help_searching) col = printSpan(win, foot_row, col, " ", caret_st);

    col = printSpan(win, foot_row, col, "   ", dim_st);
    if (q.len < app_mod.help_search_min) {
        var tb: [32]u8 = undefined;
        col = printSpan(win, foot_row, col, std.fmt.bufPrint(&tb, "type {d} or more characters", .{app_mod.help_search_min}) catch "type more", muted_st);
        return;
    }
    if (match_count == 0) {
        col = printSpan(win, foot_row, col, "no matches", warn_st);
        drawHints(win, foot_row, col + 3, "esc clear", st.hint_key, st.hint_desc);
        return;
    }
    // "m/n" with the current index accented, then the navigation keys.
    var nb: [12]u8 = undefined;
    col = printSpan(win, foot_row, col, std.fmt.bufPrint(&nb, "{d}", .{app.help_search_match + 1}) catch "?", count_st);
    var tb: [12]u8 = undefined;
    col = printSpan(win, foot_row, col, std.fmt.bufPrint(&tb, "/{d}", .{match_count}) catch "", dim_st);
    drawHints(win, foot_row, col + 3, "enter/n next  N prev  esc clear", st.hint_key, st.hint_desc);
}

/// For a command line (`"  <key>  <description>"`), the byte index just past the
/// key token, so `text[2..end]` is the key. Returns null for section notes and
/// continuation lines (deep indent, or no early two-space gap).
fn helpKeyEnd(text: []const u8) ?usize {
    if (text.len < 4) return null;
    if (!(text[0] == ' ' and text[1] == ' ' and text[2] != ' ')) return null;
    var i: usize = 2;
    while (i + 1 < text.len) : (i += 1) {
        if (text[i] == ' ' and text[i + 1] == ' ') {
            // A gap far past the key column means this is prose, not a key line.
            return if (i - 2 <= 16) i else null;
        }
    }
    return null;
}

fn drawCommandLogPopup(root: vaxis.Window, app: *app_mod.App) void {
    const st = styles();
    const log = app.git.command_log.items;
    const w: u16 = @min(@as(u16, 90), root.width -| 4);
    const h: u16 = @min(@as(u16, 20), root.height -| 2);
    const win = popup(root, w, h, "Command log", null);
    const px0: u16 = (root.width - w) / 2;
    const py0: u16 = (root.height - h) / 2;
    app.beginDialogGrid(px0 + 1, py0 + 1, win.height);
    const footer_row: u16 = win.height -| 1;
    if (log.len == 0) {
        // Reset the scroll so the "open at bottom" sentinel (maxInt) can't
        // linger and overflow the next scroll keypress.
        app.command_log_max_scroll = 0;
        app.command_log_scroll = 0;
        print(win, 0, 0, "No commands run yet.", st.muted);
        print(win, footer_row, 0, "enter/esc close", st.bottom_accent);
        return;
    }
    // Wrap every command into visual lines (long ones wrap, not cut), then show
    // a scrolled window of them with the newest at the bottom.
    const cw = win.width;
    var vis: [512][]const u8 = undefined;
    var sources: [vis.len][]const u8 = undefined; // the log entry each row was wrapped from
    var total: usize = 0;
    for (log) |entry| {
        var segs: [16][]const u8 = undefined;
        const n = wrapText(entry, cw, &segs);
        for (segs[0..n]) |s| {
            if (total >= vis.len) break;
            vis[total] = s;
            sources[total] = entry;
            total += 1;
        }
    }
    const avail: usize = footer_row; // content rows above the footer
    app.command_log_max_scroll = total -| avail;
    app.command_log_scroll = @min(app.command_log_scroll, app.command_log_max_scroll);
    app.setDialogBody(0, avail, app.command_log_scroll, vis[0..total], .{ .each = sources[0..total] }); // see drawPrPreviewPopup
    var idx: usize = app.command_log_scroll;
    var row: u16 = 0;
    while (idx < total and row < footer_row) : (idx += 1) {
        drawDialogRow(win, app, row, vis[idx], st.normal);
        row += 1;
    }
    drawScrollbarRange(root, px0 + w - 1, py0 + 1, avail, total, app.command_log_scroll, true);
    print(win, footer_row, 0, "up/down scroll   enter/esc close", st.bottom_accent);
}

fn drawPrPreviewPopup(root: vaxis.Window, app: *app_mod.App) void {
    const st = styles();
    const w: u16 = @min(@as(u16, 100), root.width -| 4);
    const h: u16 = @min(@as(u16, 28), root.height -| 2);
    const win = popup(root, w, h, "PR description", null);
    const px0: u16 = (root.width - w) / 2;
    const py0: u16 = (root.height - h) / 2;
    const footer_row: u16 = win.height -| 1;
    const cw = win.width;
    // Capture the content grid so the popup text can be mouse-selected and copied
    // on release, like the other popups.
    app.beginDialogGrid(px0 + 1, py0 + 1, win.height);

    if (app.pr_gen_active) {
        app.pr_doc_max_scroll = 0;
        var buf: [160]u8 = undefined;
        // Same spinner glyph + muted colour as the commit dialog's generation line.
        const line = std.fmt.bufPrint(&buf, "{s} Generating PR description for {s}...", .{ spinnerGlyph(app.spinner_frame), app.pr_doc_subject }) catch "Generating PR description...";
        print(win, 0, 0, line, st.muted);
        print(win, footer_row, 0, "esc cancel", st.bottom_accent);
        return;
    }
    if (app.pr_doc_failed) {
        app.pr_doc_max_scroll = 0;
        if (app.pr_doc_error) |detail| {
            // The reason can be a long path, so wrap it instead of clipping it.
            // Bound it to the buffer, backing off to a UTF-8 boundary.
            var end: usize = @min(detail.len, 480);
            while (end > 0 and end < detail.len and (detail[end] & 0xC0) == 0x80) end -= 1;
            // App-owned: the wrapped rows are recorded for mouse selection.
            const text = std.fmt.bufPrint(&app.pr_fail_buf, "PR generation failed: {s}", .{detail[0..end]}) catch "PR generation failed.";
            var segs: [6][]const u8 = undefined;
            const n = wrapText(text, cw, &segs);
            var row: u16 = 0;
            for (segs[0..n]) |seg| {
                if (row >= footer_row) break;
                drawWrappedRow(win, app, row, seg, text, st.warning);
                row += 1;
            }
        } else {
            print(win, 0, 0, "PR generation failed (check that ai_command works).", st.warning);
        }
        print(win, footer_row, 0, "r retry   esc close", st.bottom_accent);
        return;
    }

    // Header (not scrolled): an outdated warning (if the source moved since it was
    // generated), the source subject, then the generated title.
    var hr: u16 = 0;
    if (app.pr_doc_stale and hr < footer_row) {
        drawDialogRow(win, app, hr, "! Outdated: new commits since this was generated. Press r to regenerate.", st.warning);
        hr += 1;
    }
    {
        // App-owned: the row is recorded for mouse selection.
        const s = std.fmt.bufPrint(&app.pr_from_buf, "From {s}", .{app.pr_doc_subject}) catch "";
        if (hr < footer_row) {
            drawDialogRow(win, app, hr, s, st.muted);
            hr += 1;
        }
    }
    {
        var tl: [3][]const u8 = undefined;
        const tn = wrapText(app.pr_doc_title, cw, &tl);
        for (tl[0..tn]) |l| {
            if (hr < footer_row) {
                drawWrappedRow(win, app, hr, l, app.pr_doc_title, st.bottom_accent);
                hr += 1;
            }
        }
    }
    if (hr < footer_row) {
        drawDialogRow(win, app, hr, "", st.normal); // blank separator before the body
        hr += 1;
    }

    // Body: split on newlines, wrap long lines, scroll the window.
    var vis: [512][]const u8 = undefined;
    var total: usize = 0;
    var lines = std.mem.splitScalar(u8, app.pr_doc_body, '\n');
    while (lines.next()) |ln| {
        if (ln.len == 0) {
            if (total < vis.len) {
                // The empty slice at this line's place in the body (not a
                // literal ""), so a copy can tell what the body holds around it.
                vis[total] = ln;
                total += 1;
            }
            continue;
        }
        var segs: [16][]const u8 = undefined;
        const n = wrapText(ln, cw, &segs);
        for (segs[0..n]) |s| {
            if (total >= vis.len) break;
            vis[total] = s;
            total += 1;
        }
    }
    const avail: usize = footer_row -| hr;
    app.pr_doc_max_scroll = total -| avail;
    app.pr_doc_scroll = @min(app.pr_doc_scroll, app.pr_doc_max_scroll);
    // Every body line, so a drag-selection survives the wheel and can copy the
    // lines that scrolled out of view.
    // Every row is a slice of the body, which lets the copy rejoin wrapped rows
    // as the body itself reads (see `drawWrappedRow`).
    app.setDialogBody(hr, avail, app.pr_doc_scroll, vis[0..total], .{ .shared = app.pr_doc_body });
    var idx: usize = app.pr_doc_scroll;
    var row: u16 = hr;
    while (idx < total and row < footer_row) : (idx += 1) {
        drawDialogRow(win, app, row, vis[idx], st.normal);
        row += 1;
    }
    drawScrollbarRange(root, px0 + w - 1, py0 + 1 + hr, avail, total, app.pr_doc_scroll, true);
    // "b change base" only applies to a branch PR (a commit's base is its parent).
    const hint = if (app.pr_ctx_three_dot)
        "y/t/a copy body/title/both   b change base   r regenerate   scroll j/k   esc close"
    else
        "y/t/a copy body/title/both   r regenerate   scroll j/k   esc close";
    print(win, footer_row, 0, hint, st.bottom_accent);
}

fn drawOperationPopup(root: vaxis.Window, app: *app_mod.App) void {
    const st = styles();
    const w: u16 = @min(@as(u16, 86), root.width -| 4);
    const h: u16 = @min(@as(u16, 20), root.height -| 2);
    const title = if (app.op_running) "Running" else if (app.op_ok) "Done" else "Failed";
    const win = popup(root, w, h, title, null);
    const cw = win.width; // content width to wrap long lines into

    // Capture this render's content rows so the text can be mouse-selected.
    const px0: u16 = (root.width - w) / 2;
    const py0: u16 = (root.height - h) / 2;
    app.beginDialogGrid(px0 + 1, py0 + 1, win.height);

    // The command that is running / ran (wrapped).
    var cmd_lines: [3][]const u8 = undefined;
    const cmd_n = wrapText(app.op_command, cw, &cmd_lines);
    var row: u16 = 0;
    for (cmd_lines[0..cmd_n]) |ln| {
        drawWrappedRow(win, app, row, ln, app.op_command, st.title);
        row += 1;
    }

    if (app.op_running) {
        print(win, row + 1, 0, "Running...", st.muted);
        return;
    }

    // Outcome summary: green (bold) on success, red (bold) on failure — so e.g.
    // "signature verified" reads green and "signature check failed" reads red.
    const ok_style: vaxis.Style = .{ .fg = .{ .index = ui_theme.added }, .bold = true };
    const fail_style: vaxis.Style = .{ .fg = .{ .index = ui_theme.removed }, .bold = true };
    row += 1;
    var sum_lines: [4][]const u8 = undefined;
    const sum_n = wrapText(app.op_summary, cw, &sum_lines);
    for (sum_lines[0..sum_n]) |ln| {
        drawWrappedRow(win, app, row, ln, app.op_summary, if (app.op_ok) ok_style else fail_style);
        row += 1;
    }

    // Raw stdout/stderr below the summary, wrapped and scrollable by visual line.
    const footer_row: u16 = win.height -| 1;
    row += 1;
    const output_top = row;
    if (app.op_output.len > 0 and output_top < footer_row) {
        var vis: [256][]const u8 = undefined;
        const vis_n = wrapText(app.op_output, cw, &vis);
        const avail: usize = footer_row - output_top;
        app.op_max_scroll = vis_n -| avail; // clamp target for the key handler
        var idx: usize = @min(app.op_scroll, app.op_max_scroll);
        app.setDialogBody(output_top, avail, idx, vis[0..vis_n], .{ .shared = app.op_output }); // see drawPrPreviewPopup
        while (idx < vis_n and row < footer_row) : (idx += 1) {
            // The raw output (e.g. gpg's verification block) in the default
            // foreground so it's legible, not the dim muted grey.
            drawDialogRow(win, app, row, vis[idx], st.normal);
            row += 1;
        }
        // Scrollbar over just the output region, on the popup's right border
        // (same centering as popup(), mapped back to root coordinates).
        drawScrollbarRange(root, px0 + w - 1, py0 + 1 + output_top, avail, vis_n, app.op_scroll, true);
    } else {
        app.op_max_scroll = 0;
    }

    print(win, footer_row, 0, "enter dismiss   up/down scroll", st.bottom_accent);
}

fn drawTextPromptPopup(root: vaxis.Window, app: *app_mod.App) void {
    const st = styles();
    const kind = app.text_prompt_kind orelse return;
    const w: u16 = @min(@as(u16, 64), root.width -| 4);

    // Grow the popup to host a live completion list under the input (checkout by
    // name). Rows: input (0), blank (1), suggestions (2..), footer (last).
    const total = app.prompt_suggestions.items.len;
    const max_visible: u16 = 7;
    const list_rows: u16 = @intCast(@min(total, @as(usize, max_visible)));
    const height: u16 = if (total > 0) 5 + list_rows else 5;
    const win = popup(root, w, height, kind.title(), null);

    // Absolute screen origin of the popup box (mirrors popup()'s centering math)
    // so the mouse handler can map a click to a suggestion row. The interior
    // starts one cell in from the border; suggestion rows begin at interior
    // row 2, i.e. absolute row box_y + 3.
    const box_w = @min(@max(w, @as(u16, 8)), root.width);
    const box_h = @min(@max(height, @as(u16, 3)), root.height);
    const box_x = (root.width - box_w) / 2;
    const box_y = (root.height - box_h) / 2;

    // Horizontally scroll so the caret stays inside the box:
    // render the buffer starting at the scroll origin instead of clipping it.
    const caret = @min(app.prompt_cursor, app.input_buffer.items.len);
    const sc = fieldScroll(app.input_buffer.items, caret, win.width, app.prompt_scroll);
    app.prompt_scroll = sc.col_origin;
    print(win, 0, 0, app.input_buffer.items[sc.origin..], st.normal);

    if (total > 0) {
        // Vertically window the matches, following the highlight (null = none).
        const view: usize = @min(total, @as(usize, max_visible));
        const target = app.prompt_suggestion_index orelse 0;
        const vs = app_mod.viewScroll(app.prompt_suggestion_scroll, view, target);
        app.prompt_suggestion_scroll = vs.origin;
        const sel_style: vaxis.Style = .{
            .fg = .{ .index = ui_theme.selected_fg },
            .bg = .{ .index = ui_theme.selected_bg },
        };
        var i: usize = 0;
        while (i < view) : (i += 1) {
            const item_idx = vs.origin + i;
            if (item_idx >= total) break;
            const row: u16 = 2 + @as(u16, @intCast(i));
            const is_sel = if (app.prompt_suggestion_index) |s| s == item_idx else false;
            if (is_sel) {
                fillRow(win, row, sel_style);
                print(win, row, 1, app.prompt_suggestions.items[item_idx], sel_style);
            } else {
                print(win, row, 1, app.prompt_suggestions.items[item_idx], st.normal);
            }
        }
        const footer: u16 = 2 + list_rows;
        print(win, footer, 0, "enter confirm   tab complete   esc cancel", st.bottom_accent);
        // Publish the list's hit-box for mouse selection.
        app.prompt_list_x = box_x + 1;
        app.prompt_list_y = box_y + 3;
        app.prompt_list_w = win.width;
        app.prompt_list_rows = list_rows;
    } else {
        print(win, 2, 0, "enter confirm   esc cancel", st.bottom_accent);
        app.prompt_list_rows = 0;
    }
    win.showCursor(sc.view, 0);
}

fn drawCredentialPopup(root: vaxis.Window, app: *app_mod.App) void {
    const st = styles();
    const w: u16 = @min(@as(u16, 56), root.width -| 4);
    const win = popup(root, w, 5, credentials_mod.credentialTitle(app), null);
    // Scroll horizontally so the caret stays inside the box.
    const caret = @min(app.prompt_cursor, app.input_buffer.items.len);
    const sc = fieldScroll(app.input_buffer.items, caret, win.width, app.prompt_scroll);
    app.prompt_scroll = sc.col_origin;
    const visible = app.input_buffer.items[sc.origin..];
    if (credentials_mod.credentialMask(app)) {
        // Mask the secret with bullets, one per byte (credentials are ASCII, so
        // a byte maps to a column). A bullet is used instead of `*` because a
        // run of identical asterisks can be reshaped by the terminal font's
        // ligature/contextual rules, making earlier glyphs visibly shift as more
        // are typed; the dedicated bullet mask is not subject to that.
        const n = @min(visible.len, @as(usize, win.width));
        var i: u16 = 0;
        while (i < n) : (i += 1) {
            win.writeCell(i, 0, .{ .char = .{ .grapheme = "\u{2022}", .width = 1 }, .style = st.normal });
        }
    } else {
        print(win, 0, 0, visible, st.normal);
    }
    print(win, 2, 0, "enter confirm   esc cancel", st.bottom_accent);
    win.showCursor(sc.view, 0);
}

/// The selected column span `[lo, hi)` within a rendered commit row, given the
/// buffer byte offset of the row's first visible character (`base`) and how many
/// bytes are on screen (`vis_len`). Empty (0,0) when `focused` is false (the
/// selection lives in the other field) or nothing on this row is selected.
fn selCols(app: *const app_mod.App, focused: bool, base: usize, vis_len: usize) struct { lo: u16, hi: u16 } {
    if (!focused) return .{ .lo = 0, .hi = 0 };
    const r = app.commitSelRange() orelse return .{ .lo = 0, .hi = 0 };
    const lo_b = if (r.lo > base) r.lo - base else 0;
    const hi_b = if (r.hi > base) r.hi - base else 0;
    const lo = @min(lo_b, vis_len);
    const hi = @min(hi_b, vis_len);
    if (hi <= lo) return .{ .lo = 0, .hi = 0 };
    return .{ .lo = @intCast(lo), .hi = @intCast(hi) };
}

/// Render the AI-generation failure line into a commit field, appending the
/// short reason from `detail` (e.g. the ai_command's error) when present,
/// truncated with an ellipsis so the `ctrl+g to retry` hint stays visible.
/// Mirrors `print`'s (row, col) placement.
fn drawAiFailure(win: vaxis.Window, row: u16, col: u16, detail: ?[]const u8, style: vaxis.Style) void {
    const prefix = "AI generation failed";
    const suffix = "  (ctrl+g to retry)";
    if (detail) |d| {
        const fixed = prefix.len + 2 + suffix.len; // ": " joins prefix and detail
        const avail: usize = if (win.width > col) win.width - col else 0;
        if (avail > fixed + 2) {
            const budget = avail - fixed;
            var shown = d;
            var ellipsis = false;
            if (shown.len > budget) {
                shown = d[0 .. budget -| 1];
                ellipsis = true;
            }
            var buf: [256]u8 = undefined;
            if (std.fmt.bufPrint(&buf, "{s}: {s}{s}{s}", .{ prefix, shown, if (ellipsis) "\u{2026}" else "", suffix })) |m| {
                print(win, row, col, m, style);
                return;
            } else |_| {}
        }
    }
    print(win, row, col, prefix ++ suffix, style);
}

fn drawCommitPopup(root: vaxis.Window, app: *app_mod.App) void {
    const st = styles();
    const subject_focused = app.commit_field == .subject;
    // Wide enough to show the 72-column body-wrap guide (see below) with a small
    // margin, but never wider than the terminal.
    const w: u16 = @min(@as(u16, 80), root.width -| 4);
    const title = switch (app.commit_action) {
        .reword => "Reword commit",
        .amend_fixup => "Amend into commit (new message)",
        .amend => "Amend last commit (message)",
        .cherry_pick_commit => "Cherry-pick (edit message)",
        .create => "Commit message",
    };
    const win = popup(root, w, 12, title, null);

    // Capture the interior's absolute origin and reset the per-row click map so
    // the mouse handler can map a cell to a field + byte offset. win.x_off/y_off
    // are the absolute screen coordinates of the interior's top-left cell. The
    // summary and body rows fill in their entries below as they draw.
    app.commit_content_x = @intCast(@max(win.x_off, 0));
    app.commit_content_y = @intCast(@max(win.y_off, 0));
    app.commit_row_count = @min(@as(usize, win.height), app.commit_rows.len);
    for (app.commit_rows[0..app.commit_row_count]) |*r| r.* = .{};

    // The description's soft body-wrap guide column (config; 0 disables it).
    const body_guide_col: usize = app.config.commit_body_guide;

    // Field labels indicate which has focus.
    print(win, 0, 0, "Summary", if (subject_focused) st.active_title else st.muted);
    print(win, 3, 0, "Description (optional)", if (subject_focused) st.muted else st.active_title);

    // Character counter for the summary, right-aligned on its label row. It
    // shows in the warning colour and turns to the removed colour once it goes
    // over `commit_summary_limit` (default 50, the git subject convention); a
    // limit of 0 disables the red threshold (it stays the warning colour).
    const subj_len = std.unicode.utf8CountCodepoints(app.commit_buffer.items) catch app.commit_buffer.items.len;
    var count_buf: [16]u8 = undefined;
    const count_text = std.fmt.bufPrint(&count_buf, "{d}", .{subj_len}) catch "";
    const limit = app.config.commit_summary_limit;
    const count_style = if (limit > 0 and subj_len > limit) st.removed else st.warning;
    const count_col = win.width -| @as(u16, @intCast(count_text.len));
    // Keep it clear of the "Summary" label (7 cols) on a very narrow popup.
    if (count_col > 8) print(win, 0, count_col, count_text, count_style);

    // Summary: single line at row 1, scrolled horizontally to keep the caret in.
    // While empty and being generated, the field shows a spinner placeholder;
    // on failure a small non-modal status. Any typed text takes over immediately.
    const subj = app.commit_buffer.items;
    const subj_caret = @min(app.commit_cursor, subj.len);
    // Scroll by display columns, not bytes, so the caret and the field's own
    // horizontal scroll land on the right cell after wide (CJK) characters.
    // `commit_scroll` holds a display-column origin; `subj_origin` is its byte.
    const subj_caret_col = app_mod.displayColumn(subj, subj_caret);
    const subj_sc = app_mod.viewScroll(app.commit_scroll, win.width, subj_caret_col);
    app.commit_scroll = subj_sc.origin;
    const subj_origin = app_mod.byteAtColumn(subj, subj_sc.origin);
    const subj_view: u16 = @intCast(subj_caret_col - app_mod.displayColumn(subj, subj_origin));
    // The placeholder replaces the field while generating (including a regenerate
    // over existing text), but only until the user types: an edit advances the
    // revision past the one captured when generation began, and their text takes
    // over immediately.
    const title_generating = app.commit_ai_title_state == .generating and
        app.commit_title_revision == app.commit_title_gen_rev;
    if (title_generating) {
        var sb: [96]u8 = undefined;
        const m = std.fmt.bufPrint(&sb, "{s} Generating commit title...", .{spinnerGlyph(app.spinner_frame)}) catch "Generating...";
        print(win, 1, 0, m, st.muted);
    } else if (app.commit_ai_title_state == .failed and subj.len == 0) {
        drawAiFailure(win, 1, 0, app.commit_ai_error, st.warning);
    } else {
        const vis = subj[subj_origin..];
        const sel = selCols(app, subject_focused, subj_origin, vis.len);
        printAnsi(win, 1, vis, st.normal, sel.lo, sel.hi, 0);
        app.commit_rows[1] = .{ .kind = .summary, .base = subj_origin, .vis_len = vis.len };
    }

    // Body: multi-line area from row 4 down to the footer, scrolled in both axes.
    const body_top: u16 = 4;
    const footer_row: u16 = win.height -| 1;
    const body_h: usize = if (footer_row > body_top) footer_row - body_top else 0;
    const body = app.commit_body_buffer.items;
    const b_caret = @min(app.commit_body_cursor, body.len);
    var caret_line: usize = 0;
    var caret_line_start: usize = 0;
    for (body[0..b_caret], 0..) |b, bi| {
        if (b == '\n') {
            caret_line += 1;
            caret_line_start = bi + 1;
        }
    }
    var caret_line_end = b_caret;
    while (caret_line_end < body.len and body[caret_line_end] != '\n') caret_line_end += 1;
    const caret_line_bytes = body[caret_line_start..caret_line_end];
    // Caret column in display cells within its line (wide-character aware), so
    // CJK text places the caret and scrolls the body by columns, not bytes.
    const caret_col = app_mod.displayColumn(caret_line_bytes, b_caret - caret_line_start);
    // Total body rows (no soft-wrap: one row per newline-separated line), and the
    // furthest the view can scroll while still showing a full page.
    var total_lines: usize = 1;
    for (body) |b| {
        if (b == '\n') total_lines += 1;
    }
    const max_y_origin = if (total_lines > body_h) total_lines - body_h else 0;
    // Reveal the caret only when it *moved* (typing / arrow keys); a wheel scroll
    // leaves the view where the user parked it, even with the caret off-screen.
    const caret_moved = app.commit_body_cursor != app.commit_body_last_caret;
    app.commit_body_last_caret = app.commit_body_cursor;
    var y_origin = @min(app.commit_body_scroll_y, max_y_origin);
    if (caret_moved) {
        if (caret_line < y_origin) {
            y_origin = caret_line;
        } else if (body_h > 0 and caret_line >= y_origin + body_h) {
            y_origin = caret_line + 1 - body_h;
        }
    }
    app.commit_body_scroll_y = y_origin;
    const scx = app_mod.viewScroll(app.commit_body_scroll_x, win.width, caret_col);
    app.commit_body_scroll_x = scx.origin; // a display-column origin, shared by every line
    // The caret's column within the field, from the scrolled origin of its line.
    const cl_origin_byte = app_mod.byteAtColumn(caret_line_bytes, scx.origin);
    const body_caret_view: u16 = @intCast(caret_col - app_mod.displayColumn(caret_line_bytes, cl_origin_byte));

    // A soft vertical guide at the configured body-wrap column, drawn *under*
    // the description text: where a line reaches it the text renders over it,
    // shorter and empty rows keep the marker. Disabled when the column is 0,
    // and auto-hidden when the popup is too narrow to show it; tracks
    // horizontal scroll.
    if (body_guide_col > 0 and body_guide_col >= scx.origin) {
        const guide_screen_col = body_guide_col - scx.origin;
        if (guide_screen_col < win.width) {
            const gx: u16 = @intCast(guide_screen_col);
            var gr: u16 = body_top;
            while (gr < footer_row) : (gr += 1) {
                win.writeCell(gx, gr, .{ .char = .{ .grapheme = "\u{2502}", .width = 1 }, .style = st.muted });
            }
        }
    }

    const desc_generating = app.commit_ai_desc_state == .generating and
        app.commit_desc_revision == app.commit_desc_gen_rev;
    if (desc_generating) {
        var sb: [96]u8 = undefined;
        const m = std.fmt.bufPrint(&sb, "{s} Generating commit description...", .{spinnerGlyph(app.spinner_frame)}) catch "Generating...";
        print(win, body_top, 0, m, st.muted);
    } else if (app.commit_ai_desc_state == .failed and body.len == 0) {
        drawAiFailure(win, body_top, 0, app.commit_ai_error, st.warning);
    } else {
        var lines = std.mem.splitScalar(u8, body, '\n');
        var idx: usize = 0;
        var drawn: usize = 0;
        while (lines.next()) |line| : (idx += 1) {
            if (idx < y_origin) continue;
            if (drawn >= body_h) break;
            const row: u16 = body_top + @as(u16, @intCast(drawn));
            // Byte offset of this line within the body buffer (for selection and
            // click mapping), plus the horizontal-scroll offset into it.
            const line_start = @intFromPtr(line.ptr) - @intFromPtr(body.ptr);
            // Slice each line at the shared display-column origin (converted to a
            // byte offset per line), so wide characters scroll by columns.
            const line_origin = app_mod.byteAtColumn(line, scx.origin);
            const vis = line[line_origin..];
            const base = line_start + line_origin;
            const sel = selCols(app, !subject_focused, base, vis.len);
            printAnsi(win, row, vis, st.normal, sel.lo, sel.hi, 0);
            app.commit_rows[row] = .{ .kind = .body, .base = base, .vis_len = vis.len };
            drawn += 1;
        }
    }

    // Scrollbar over the multi-line description when it overflows, on the right
    // border (same centering as popup(); the popup height is the fixed 12).
    const body_lines = std.mem.count(u8, body, "\n") + 1;
    const px: u16 = (root.width - w) / 2;
    const py: u16 = (root.height - 12) / 2;
    drawScrollbarRange(root, px + w - 1, py + 1 + body_top, body_h, body_lines, y_origin, !subject_focused);

    const footer_text = if (app.config.aiConfigured())
        "tab: field   enter: commit/newline   ctrl+g: AI   esc: cancel"
    else
        "tab: switch field   enter: commit / newline   esc: cancel";
    print(win, footer_row, 0, footer_text, st.bottom_accent);

    // Hide the caret while the focused field shows the generation placeholder,
    // so it doesn't blink in the middle of "Generating...".
    if (subject_focused) {
        if (!title_generating) win.showCursor(subj_view, 1);
    } else if (!desc_generating) {
        // Only show the body caret when it is within the scrolled view; a wheel
        // scroll can push it off-screen, and then it should simply not be drawn.
        if (caret_line >= y_origin and caret_line < y_origin + body_h) {
            const cursor_row: u16 = body_top + @as(u16, @intCast(caret_line - y_origin));
            win.showCursor(body_caret_view, cursor_row);
        }
    }
}

/// Centered, bordered, opaque popup window. Fills its region first so the
/// panels underneath do not bleed through, draws a rounded border and a title,
/// and returns the inner content window.
/// One popup is visible at a time, so a single module-owned buffer backs its
/// title (see the note in `popup`).
var popup_title_buf: [256]u8 = undefined;

fn popup(root: vaxis.Window, width: u16, height: u16, title: []const u8, scroll: ?ScrollInfo) vaxis.Window {
    const w = @min(@max(width, 8), root.width);
    const h = @min(@max(height, 3), root.height);
    const x: u16 = (root.width - w) / 2;
    const y: u16 = (root.height - h) / 2;
    const raw = root.child(.{ .x_off = x, .y_off = y, .width = w, .height = h });
    var row: u16 = 0;
    while (row < h) : (row += 1) fillRow(raw, row, styles().normal);
    const inner = raw.child(.{
        .border = .{
            .where = .all,
            .style = styles().active_border,
            .glyphs = .single_rounded,
        },
    });
    // vaxis stores a cell's grapheme by reference and the frame is flushed after
    // render() returns, so a title passed via `printSegment` must outlive this
    // call. Copy it into the module buffer so callers may pass a stack-built
    // string safely. (The local `print*` helpers map bytes through static glyphs,
    // so list/body text drawn with them needs no such care.)
    const n = @min(title.len, popup_title_buf.len);
    @memcpy(popup_title_buf[0..n], title[0..n]);
    _ = raw.printSegment(.{ .text = popup_title_buf[0..n], .style = styles().active_title }, .{
        .row_offset = 0,
        .col_offset = 2,
        .wrap = .none,
    });
    if (scroll) |s| drawScrollbar(raw, s.len, s.pos, true);
    return inner;
}

fn drawStatusFilterPopup(root: vaxis.Window, app: *const app_mod.App) void {
    const st = styles();
    const options = app_mod.status_filter_options;
    const w: u16 = 38;
    const h: u16 = @intCast(options.len + 2);
    const win = popup(root, w, h, "Status filter", null);
    for (options, 0..) |option, idx| {
        var buf: [64]u8 = undefined;
        const marker: u8 = if (option == app.file_display_filter) '*' else ' ';
        const line = std.fmt.bufPrint(&buf, "{c} {s}", .{ marker, option.label() }) catch option.label();
        drawSelectable(win, @intCast(idx), line, st.normal, selOf(idx == app.status_filter_index, true));
    }
}

fn drawMenuPopup(root: vaxis.Window, app: *const app_mod.App) void {
    const st = styles();
    const menu = app.active_menu orelse return;
    const warn_text = "This cannot be undone.";

    var content: usize = menu.title.len;
    for (menu.items) |item| content = @max(content, item.label.len);
    if (menu.subtitle) |s| content = @max(content, s.len + 2); // 2-space indent
    if (menu.warn) content = @max(content, warn_text.len);

    // Optional header: the target path, a yellow warning, then a blank line
    // before the choices — the discard menu's version of the discard-all prompt.
    const has_header = menu.subtitle != null or menu.warn;
    var header_rows: u16 = 0;
    if (menu.subtitle != null) header_rows += 1;
    if (menu.warn) header_rows += 1;
    if (has_header) header_rows += 1; // blank separator

    const w: u16 = @intCast(@min(@as(usize, root.width -| 4), content + 6));
    const h: u16 = @intCast(menu.items.len + header_rows + 2);
    const win = popup(root, w, h, menu.title, null);

    var row: u16 = 0;
    if (menu.subtitle) |s| {
        var buf: [1200]u8 = undefined;
        const avail: usize = win.width -| 2; // columns after the "  " indent
        // A path wider than the popup keeps its tail (the filename) visible,
        // left-truncated with "..." — the leading directories are what to drop.
        const line = if (s.len <= avail)
            std.fmt.bufPrint(&buf, "  {s}", .{s}) catch s
        else
            std.fmt.bufPrint(&buf, "  ...{s}", .{s[s.len -| (avail -| 3)..]}) catch s;
        print(win, row, 0, line, st.normal);
        row += 1;
    }
    if (menu.warn) {
        print(win, row, 0, warn_text, st.warning);
        row += 1;
    }
    if (has_header) row += 1; // blank separator

    for (menu.items, 0..) |item, idx| {
        drawSelectable(win, row + @as(u16, @intCast(idx)), item.label, st.normal, selOf(idx == menu.index, true));
    }
}

fn drawConfirmPopup(root: vaxis.Window, app: *app_mod.App) void {
    // The discard-all prompt lists every file it will wipe, scrollable when the
    // list is longer than the popup — so nothing gets discarded unseen.
    if (app.pending_confirmation == .discard_all and app.data.files.len > 0)
        return drawDiscardConfirmPopup(root, app);
    app.confirm_list_view_h = 0; // no scrollable body on the other prompts

    const st = styles();
    // Use the App-owned buffer (not a stack one) so the rows recorded for mouse
    // selection below stay valid when the selection is copied between frames.
    const text = app.confirmationText(&app.confirm_text_buf);
    const title = switch (app.pending_confirmation orelse .discard_all) {
        .discard_all => "Discard all changes",
        .amend => "Amend last commit",
        .merge_branch => "Merge branch",
        .rebase_branch => "Rebase branch",
        .delete_tag => "Delete tag",
        .force_tag => "Overwrite tag",
        .force_checkout => "Force checkout",
        .checkout_ref => "Checkout",
        .delete_remote_branch => "Delete remote branch",
        .remove_worktree => "Remove worktree",
        .remove_submodule => "Remove submodule",
        .remove_remote => "Remove remote",
        .merge_remote => "Merge remote branch",
        .rebase_remote => "Rebase onto remote branch",
        .undo => "Undo",
        .force_push, .force_push_plain => "Force push",
        .drop_commit => "Drop commit",
        .squash_commit => "Squash commit",
        .delete_index_lock => "Git locked",
        .prune_remote_refs => "Stale remote ref",
        .reset_patch => "Discard patch",
        .remove_recent_repo => "Remove from recent list",
        .pull_reset_upstream => "Reset to remote",
        .discard_selection => "Discard changes",
        .drop_stash => "Drop stash",
        .reset_hard => "Hard reset",
        .delete_fully_merged_branch => switch (app.confirm_target) {
            .delete_branches => |d| if (d.names.len > 1) "Delete branches" else "Delete branch",
            else => "Delete branch",
        },
        .delete_branch => switch (app.confirm_target) {
            .delete_branches => |d| if (d.names.len > 1) "Force delete branches" else "Force delete branch",
            else => "Force delete branch",
        },
        .force_remove_worktree => "Remove worktree",
    };
    // Wrap the message so a long prompt (e.g. a worktree path) stays readable
    // inside the box instead of being clipped, growing the popup's height.
    const content_w: u16 = @min(@as(u16, 64), root.width -| 6);
    var lines: [24][]const u8 = undefined;
    const n = wrapText(text, content_w, &lines);
    var longest: usize = 34; // keep room for the footer hint (its full width)
    for (lines[0..n]) |ln| longest = @max(longest, ln.len);
    const w: u16 = @intCast(@min(@as(usize, root.width -| 2), longest + 4));
    // Inner height needs n text rows + a blank + the footer row; +2 more for the
    // border, so the popup is n + 4 tall (clamped to the screen).
    const h: u16 = @intCast(@min(@as(usize, root.height -| 2), n + 4));
    const win = popup(root, w, h, title, null);
    const px0: u16 = (root.width - w) / 2;
    const py0: u16 = (root.height - h) / 2;
    app.beginDialogGrid(px0 + 1, py0 + 1, win.height);
    const shown = @min(n, @as(usize, win.height -| 1)); // keep the footer row clear
    // drawDialogRow records each row so the message can be selected and copied
    // with the mouse (drag to select, release to copy), like the other popups.
    for (lines[0..shown], 0..) |ln, idx| drawWrappedRow(win, app, @intCast(idx), ln, text, st.normal);
    print(win, win.height -| 1, 0, "(y/enter) confirm   (n/esc) cancel", st.bottom_accent);
}

/// The discard-all confirmation: a header warning, the scrollable list of every
/// file `D` will discard (status code + path), and a footer. The count lives in
/// the title so it stays visible while scrolling.
fn drawDiscardConfirmPopup(root: vaxis.Window, app: *app_mod.App) void {
    const st = styles();
    const files = app.data.files;
    const nfiles = files.len;

    var title_buf: [48]u8 = undefined;
    const title = std.fmt.bufPrint(&title_buf, "Discard all changes ({d} {s})", .{ nfiles, if (nfiles == 1) "file" else "files" }) catch "Discard all changes";

    const warn = "This cannot be undone.";
    // Reserve width for the widest possible footer (both hints present).
    const footer_full = "j/k scroll   H/L pan   (y/enter) confirm   (n/esc) cancel";

    // `max_row_w` is the widest "  XY path" row; the popup width fits that (and
    // the warning/footer), capped to the screen — anything wider pans with H/L.
    var max_row_w: usize = 0;
    for (files) |f| max_row_w = @max(max_row_w, f.path.len + 5);
    const longest: usize = @max(@max(warn.len, footer_full.len), max_row_w);
    const w: u16 = @intCast(@min(@as(usize, root.width -| 2), longest + 4));

    // Height: header + N rows + footer + border, clamped to the screen.
    const h: u16 = @intCast(@min(@as(usize, root.height -| 2), nfiles + 4));
    const win_h: usize = @as(usize, h) -| 2; // inside the border
    const view_h: u16 = @intCast(win_h -| 2); // minus header + footer rows
    app.confirm_list_view_h = view_h;

    const max_scroll = nfiles -| view_h;
    if (app.confirm_scroll > max_scroll) app.confirm_scroll = max_scroll;
    const scrollable = nfiles > view_h;

    const scroll_info: ?ScrollInfo = if (scrollable) .{ .len = nfiles, .pos = app.confirm_scroll } else null;
    const win = popup(root, w, h, title, scroll_info);

    // Clamp the horizontal pan to the widest row that overflows the popup.
    const max_hscroll: u16 = @intCast(max_row_w -| win.width);
    if (app.confirm_hscroll > max_hscroll) app.confirm_hscroll = max_hscroll;
    const h_off = app.confirm_hscroll;
    const pannable = max_hscroll > 0;

    // Record the rows for mouse selection (drag to select, release to copy),
    // like the other confirmation popups. The recorded slices live in an
    // App-owned buffer so they stay valid until the selection is copied.
    const px0: u16 = (root.width - w) / 2;
    const py0: u16 = (root.height - h) / 2;
    app.beginDialogGrid(px0 + 1, py0 + 1, win.height);

    print(win, 0, 0, warn, st.warning);

    var used: usize = 0;
    var row: u16 = 1;
    var i: usize = app.confirm_scroll;
    while (i < nfiles and row <= view_h) : (i += 1) {
        const f = files[i];
        // git's two-column XY status (e.g. "M ", " M", "??") before the path.
        if (std.fmt.bufPrint(app.discard_rows_buf[used..], "  {c}{c} {s}", .{ f.short_status[0], f.short_status[1], f.path })) |line| {
            used += line.len;
            // setDialogRow + printAnsi (not drawDialogRow) so the horizontal pan
            // applies while the drag-selection highlight stays correct.
            app.setDialogRow(row, line);
            const sel = app.dialogRowSelection(row);
            const lo: u16 = if (sel) |s| s.lo else 0;
            const hi: u16 = if (sel) |s| s.hi else 0;
            printAnsi(win, row, line, st.normal, lo, hi, h_off);
        } else |_| {
            // Buffer exhausted (a very tall popup with long paths): still show
            // the path, just not selectable.
            print(win, row, 0, f.path, st.normal);
        }
        row += 1;
    }

    // Footer hints reflect which motions actually apply right now.
    const footer = if (scrollable and pannable)
        "j/k scroll   H/L pan   (y/enter) confirm   (n/esc) cancel"
    else if (scrollable)
        "j/k scroll   (y/enter) confirm   (n/esc) cancel"
    else if (pannable)
        "H/L pan   (y/enter) confirm   (n/esc) cancel"
    else
        "(y/enter) confirm   (n/esc) cancel";
    print(win, win.height -| 1, 0, footer, st.bottom_accent);
}

/// Content size and scroll position for a panel's scrollbar. `len` is the total
/// number of lines/items, `pos` the index of the first visible one.
const ScrollInfo = struct { len: usize, pos: usize };

const scrollbar_glyph = "▐"; // U+2590, drawn on the right border

/// Scrollbar info for a list panel: total items and the current view offset.
fn listScrollInfo(app: *const app_mod.App, focus: model.Focus) ScrollInfo {
    return .{ .len = app.activeListLen(focus), .pos = app.listScroll(focus) };
}

/// `title` is drawn via `printSegment`, which keeps a reference to the bytes
/// until the post-render flush — so it must be a string literal or App-owned
/// memory (e.g. `app.*_title_buf`), never a stack buffer local to `render`.
/// Draw a panel's rounded border + scrollbar and return the outer (`raw`, for
/// the title row) and inner (content) windows. `raw == inner` when too small.
const PanelFrame = struct { raw: vaxis.Window, inner: vaxis.Window };

/// Draw the border of a squeezed side panel (1-2 rows) as a title-only bar: a
/// top border line (carrying the caller's title) plus, when there's a second
/// row, a bottom border — no sides, no content. Keeps an over-shrunk panel
/// framed and identifiable instead of spilling its list rows border-less.
fn drawCollapsedBorder(raw: vaxis.Window, w: u16, h: u16, style: vaxis.Style) void {
    if (w < 2) return;
    raw.writeCell(0, 0, .{ .char = .{ .grapheme = "╭", .width = 1 }, .style = style });
    raw.writeCell(w - 1, 0, .{ .char = .{ .grapheme = "╮", .width = 1 }, .style = style });
    var c: u16 = 1;
    while (c < w - 1) : (c += 1) raw.writeCell(c, 0, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = style });
    if (h >= 2) {
        raw.writeCell(0, 1, .{ .char = .{ .grapheme = "╰", .width = 1 }, .style = style });
        raw.writeCell(w - 1, 1, .{ .char = .{ .grapheme = "╯", .width = 1 }, .style = style });
        var c2: u16 = 1;
        while (c2 < w - 1) : (c2 += 1) raw.writeCell(c2, 1, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = style });
    }
}

fn panelBorder(root: vaxis.Window, x: u16, y: u16, w: u16, h: u16, focused: bool, scroll: ?ScrollInfo) PanelFrame {
    const raw = root.child(.{ .x_off = @intCast(x), .y_off = @intCast(y), .width = w, .height = h });
    if (w < 4 or h == 0) return .{ .raw = raw, .inner = raw };
    const st = styles();
    if (h < 3) {
        // Collapsed to a title-only bar: the caller still draws its title onto
        // row 0 (over this border fill), but the inner window has zero rows so
        // the list content draws nothing.
        drawCollapsedBorder(raw, w, h, if (focused) st.active_border else st.inactive_border);
        const inner = raw.child(.{ .x_off = 0, .y_off = @intCast(h), .width = w, .height = 0 });
        return .{ .raw = raw, .inner = inner };
    }
    const border_style = if (focused) st.active_border else st.inactive_border;
    const inner = raw.child(.{
        .border = .{
            .where = .all,
            .style = border_style,
            .glyphs = .single_rounded,
        },
    });
    if (scroll) |s| drawScrollbar(raw, s.len, s.pos, focused);
    return .{ .raw = raw, .inner = inner };
}

fn panel(root: vaxis.Window, x: u16, y: u16, w: u16, h: u16, title: []const u8, focused: bool, scroll: ?ScrollInfo) vaxis.Window {
    const frame = panelBorder(root, x, y, w, h, focused, scroll);
    // h in 1..2 is a collapsed title-bar (panelBorder drew its border): still
    // draw the title onto row 0, just no content (inner is empty).
    if (w < 4 or h == 0) return frame.inner;
    const st = styles();
    _ = frame.raw.printSegment(.{ .text = title, .style = if (focused) st.active_title else st.title }, .{
        .row_offset = 0,
        .col_offset = 2,
        .wrap = .none,
    });
    return frame.inner;
}

/// Write `text` on the title row at column `col` (clipped to leave the last
/// column for the border), returning the column after it. Uses `printSpan`,
/// which copies each byte into its cell via the glyph table — unlike vaxis
/// `printSegment`, which stores the grapheme *by reference* and would render
/// garbage when the title is backed by a stack buffer (the `[N]` / filter text).
fn drawTitleSpan(raw: vaxis.Window, w: u16, col: u16, text: []const u8, style: vaxis.Style) u16 {
    const limit = w -| 1;
    if (col >= limit) return col;
    const avail = limit - col;
    const shown = if (text.len > avail) text[0..avail] else text;
    return printSpan(raw, 0, col, shown, style);
}

/// A panel whose title is the strip of views that `[`/`]` switches between (the
/// active one highlighted, the rest dimmed), joined by " - ". `number` is the
/// optional `[N]` focus-key hint; `suffix` is trailing text (e.g. a filter).
fn tabbedPanel(root: vaxis.Window, x: u16, y: u16, w: u16, h: u16, number: ?u8, tabs: []const []const u8, active: usize, suffix: []const u8, focused: bool, scroll: ?ScrollInfo) vaxis.Window {
    const frame = panelBorder(root, x, y, w, h, focused, scroll);
    // h in 1..2 is a collapsed title-bar (panelBorder drew its border): still
    // draw the tab strip onto row 0, just no content (inner is empty).
    if (w < 4 or h == 0) return frame.inner;
    const st = styles();
    const active_style = if (focused) st.active_title else st.title;

    var col: u16 = 2;
    if (number) |n| {
        var nbuf: [8]u8 = undefined;
        col = drawTitleSpan(frame.raw, w, col, std.fmt.bufPrint(&nbuf, "[{d}] ", .{n}) catch "", st.title);
    }
    for (tabs, 0..) |tab, i| {
        if (i > 0) col = drawTitleSpan(frame.raw, w, col, " - ", st.muted);
        col = drawTitleSpan(frame.raw, w, col, tab, if (i == active) active_style else st.muted);
    }
    if (suffix.len > 0) {
        // The suffix is the panel's active-filter hint (Files / Branches /
        // Commits); draw it in the warning colour so a filtered list stands out.
        col = drawTitleSpan(frame.raw, w, col, " ", st.muted);
        _ = drawTitleSpan(frame.raw, w, col, suffix, st.warning);
    }
    return frame.inner;
}

/// Draw a proportional scrollbar thumb on a panel's right border when its
/// content is taller than the visible area (otherwise nothing). The thumb size
/// reflects the visible fraction and its position the scroll offset.
const Thumb = struct { start: usize, size: usize };

/// Thumb position/size for a `track`-row scrollbar over `len` items scrolled to
/// `pos`. Null when the content fits (no scrollbar needed).
fn scrollbarThumb(track: usize, len: usize, pos: usize) ?Thumb {
    if (track < 1 or len <= track) return null;
    const max_scroll = len - track;
    var size = (track * track) / len; // proportional to the visible fraction
    if (size < 1) size = 1;
    if (size > track) size = track;
    const span = track - size; // travel range
    const p = @min(pos, max_scroll);
    const start = if (max_scroll == 0) 0 else (p * span) / max_scroll;
    return .{ .start = start, .size = size };
}

/// Draw a scrollbar thumb in `win` at column `col`, over a `track`-row region
/// starting at `top`, for `len` items scrolled to `pos`. Nothing if it fits.
fn drawScrollbarRange(win: vaxis.Window, col: u16, top: u16, track: usize, len: usize, pos: usize, focused: bool) void {
    const t = scrollbarThumb(track, len, pos) orelse return;
    const st = styles();
    const style = if (focused) st.active_border else st.inactive_border;
    var i: usize = 0;
    while (i < t.size) : (i += 1) {
        win.writeCell(col, @intCast(top + t.start + i), .{ .char = .{ .grapheme = scrollbar_glyph, .width = 1 }, .style = style });
    }
}

/// Scrollbar on a bordered window's right edge, spanning its inner height.
fn drawScrollbar(raw: vaxis.Window, len: usize, pos: usize, focused: bool) void {
    drawScrollbarRange(raw, raw.width - 1, 1, raw.height -| 2, len, pos, focused);
}

/// The collapsed Status panel (config `collapse_status`): a single title-bar row
/// that keeps the identity line, `[1] Status  <repo> → <branch> <ahead/behind>`,
/// drawn onto the border row like `tabbedPanel` does its tab strip. `App.
/// statusCollapsed` only returns true when the repo is quiet, so the richer
/// line-1/line-2 content (op spinner, state, diffing, filters) is never what we
/// drop here.
fn drawStatusTitleBar(root: vaxis.Window, x: u16, y: u16, w: u16, focused: bool, app: *const app_mod.App) void {
    const frame = panelBorder(root, x, y, w, 1, focused, null);
    if (w < 4) return;
    const st = styles();
    var col: u16 = 2;
    col = drawTitleSpan(frame.raw, w, col, "[1] Status", if (focused) st.active_title else st.title);
    col = drawTitleSpan(frame.raw, w, col, "  ", st.muted);
    // Breadcrumb of parent repos when drilled into a worktree/submodule.
    for (app.repo_stack.items) |parent| {
        col = drawTitleSpan(frame.raw, w, col, std.fs.path.basename(parent), st.muted);
        col = drawTitleSpan(frame.raw, w, col, " / ", st.muted);
    }
    col = drawTitleSpan(frame.raw, w, col, std.fs.path.basename(app.git.root), st.normal);
    col = drawTitleSpan(frame.raw, w, col, " ", st.muted);
    col = drawTitleSpan(frame.raw, w, col, glyph_to_branch, st.muted);
    col = drawTitleSpan(frame.raw, w, col, " ", st.muted);
    col = drawTitleSpan(frame.raw, w, col, app.data.current_branch, if (focused) st.active_title else st.title);
    // Ahead/behind (or "(upstream gone)"), only if a few columns remain so the
    // glyphs never collide with the border corner.
    if (col + 12 < w) {
        col = drawTitleSpan(frame.raw, w, col, " ", st.muted);
        if (app.data.upstream_gone) {
            _ = drawTitleSpan(frame.raw, w, col, "(upstream gone)", withFg(st.muted, ui_theme.unstaged));
        } else {
            _ = drawBranchStatus(frame.raw, 0, col, st.muted, app.data.upstream != null, app.data.ahead orelse 0, app.data.behind orelse 0);
        }
    }
}

/// Label a newer release on the right of the main panel's top border, where it
/// covers nothing and asks for nothing. The wording shortens to fit beside the
/// panel's title, whichever one the current view has drawn, and gives way
/// entirely when there is no room.
fn drawUpdateBadge(root: vaxis.Window, x: u16, y: u16, w: u16, app: *const app_mod.App) void {
    const version = app.availableUpdate() orelse return;
    if (w < 4) return;
    const raw = root.child(.{ .x_off = @intCast(x), .y_off = @intCast(y), .width = w, .height = 1 });
    // The free stretch of border, from the right: one border cell stays on
    // either side of the badge.
    const end = w - 2;
    var start = end;
    while (start > 1) : (start -= 1) {
        const cell = raw.readCell(start - 1, 0) orelse break;
        if (!std.mem.eql(u8, cell.char.grapheme, "─")) break;
    }
    var buf: [96]u8 = undefined;
    const label = updateBadgeLabel(&buf, version, end - start -| 1) orelse return;
    // Dark text on a filled label, like the ref labels in the commit graph.
    _ = printSpan(raw, 0, end - @as(u16, @intCast(label.len)), label, .{ .fg = .{ .index = 0 }, .bg = .{ .index = ui_theme.header } });
}

/// The longest wording of the update badge that fits in `room` columns.
fn updateBadgeLabel(buf: []u8, version: updatecheck_mod.Version, room: usize) ?[]const u8 {
    const full = std.fmt.bufPrint(buf, " ziggity {d}.{d}.{d} available ", .{ version.major, version.minor, version.patch }) catch return null;
    if (full.len <= room) return full;
    const short = std.fmt.bufPrint(buf, " ziggity {d}.{d}.{d} ", .{ version.major, version.minor, version.patch }) catch return null;
    return if (short.len <= room) short else null;
}

fn drawStatus(win: vaxis.Window, app: *const app_mod.App) void {
    const st = styles();

    // Line 0: [<parent> / ...] <repo> → <branch>  <ahead/behind status>
    const repo = std.fs.path.basename(app.git.root);
    var col: u16 = 0;
    // Breadcrumb of parent repos when drilled into a worktree/submodule (esc
    // walks back out one level at a time).
    for (app.repo_stack.items) |parent| {
        col = printSpan(win, 0, col, std.fs.path.basename(parent), st.muted);
        col = printSpan(win, 0, col, " / ", st.muted);
    }
    col = printSpan(win, 0, col, repo, st.normal);
    col = printSpan(win, 0, col, " ", st.muted);
    col = printGlyph(win, 0, col, glyph_to_branch, st.muted);
    col = printSpan(win, 0, col, " ", st.muted);
    col = printSpan(win, 0, col, app.data.current_branch, st.active_title);
    col = printSpan(win, 0, col, " ", st.muted);
    if (app.data.upstream_gone) {
        // The upstream was deleted on the remote — flag it (red), matching the
        // branches panel, instead of a misleading "in sync" tick.
        _ = printSpan(win, 0, col, "(upstream gone)", withFg(st.muted, ui_theme.unstaged));
    } else {
        _ = drawBranchStatus(win, 0, col, st.muted, app.data.upstream != null, app.data.ahead orelse 0, app.data.behind orelse 0);
    }

    // Line 1: a running foreground op (network or slow mutation) takes
    // priority with an animated spinner, then merge/rebase state, then a
    // worktree summary.
    if (app.foregroundBusy()) {
        const gerund = if (app.initial_load_pending)
            "loading"
        else if (app.mutation_active or app.mutation_requested != null)
            app.mutation_gerund
        else
            app.async_op.gerund();
        var buf: [80]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{s} {s}...", .{ spinnerGlyph(app.spinner_frame), gerund }) catch "working...";
        print(win, 1, 0, line, st.bottom_accent);
    } else if (app.data.state != .clean) {
        var buf: [128]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{s} - m: menu (continue, abort)", .{app.data.state.label()}) catch app.data.state.label();
        print(win, 1, 0, line, st.warning);
    } else if (app.data.bisecting) {
        print(win, 1, 0, "BISECTING - b: mark good/bad/skip/reset", st.warning);
    } else if (app.data.files.len == 0) {
        print(win, 1, 0, "working tree clean", st.muted);
    } else {
        var buf: [128]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{d} staged, {d} unstaged", .{ app.data.stagedCount(), app.data.unstagedCount() }) catch "";
        print(win, 1, 0, line, st.muted);
    }

    // Lines 2+: mode indicators, one per line. First the diffing-mode banner
    // (when a base is marked), then every active filter. The diffing base takes
    // over the main panel, so it is easy to forget you are in it; flag it here
    // with the same ◆ its base row carries, and spell out that esc leaves the
    // mode. Header colour, distinct from the warning-coloured filters below.
    var filter_row: u16 = 2;
    if (app.diff_base) |diff_ref| {
        const dots: []const u8 = if (app.diff_three_dot) "..." else "..";
        var dbuf: [256]u8 = undefined;
        const line = std.fmt.bufPrint(&dbuf, "{s} diffing from {s}{s} (esc exits, W options)", .{ glyph_diff_base, diffTitleRef(diff_ref), dots }) catch "diffing (esc exits)";
        print(win, filter_row, 0, line, withFg(st.normal, ui_theme.header));
        filter_row += 1;
    }
    if (app.anyFileFilterActive()) {
        var fbuf: [256]u8 = undefined;
        const line = if (app.fileDisplayFilterActive() and app.fileFilterActive())
            std.fmt.bufPrint(&fbuf, "filtering files ({s}, {d}/{d}: {s})", .{ app.file_display_filter.label(), app.visibleFileCount(), app.data.files.len, app.file_filter }) catch return
        else if (app.fileDisplayFilterActive())
            std.fmt.bufPrint(&fbuf, "filtering files ({s}, {d}/{d})", .{ app.file_display_filter.label(), app.visibleFileCount(), app.data.files.len }) catch return
        else
            std.fmt.bufPrint(&fbuf, "filtering files ({d}/{d}: {s})", .{ app.visibleFileCount(), app.data.files.len, app.file_filter }) catch return;
        print(win, filter_row, 0, line, st.warning);
        filter_row += 1;
    }
    if (app.branchFilterActive()) {
        var bbuf: [200]u8 = undefined;
        const line = std.fmt.bufPrint(&bbuf, "filtering branches (name: {s})", .{app.branch_filter}) catch return;
        print(win, filter_row, 0, line, st.warning);
        filter_row += 1;
    }
    if (app.remoteBranchFilterActive()) {
        var rbuf: [200]u8 = undefined;
        const line = std.fmt.bufPrint(&rbuf, "filtering remote branches (name: {s})", .{app.remote_branch_filter}) catch return;
        print(win, filter_row, 0, line, st.warning);
        filter_row += 1;
    }
    if (app.tagFilterActive()) {
        var tbuf: [200]u8 = undefined;
        const line = std.fmt.bufPrint(&tbuf, "filtering tags (name: {s})", .{app.tag_filter}) catch return;
        print(win, filter_row, 0, line, st.warning);
        filter_row += 1;
    }
    var cbuf: [200]u8 = undefined;
    const commit_filter: ?[]const u8 = if (app.git.log_author) |a|
        (std.fmt.bufPrint(&cbuf, "filtering commits (author: {s})", .{a}) catch null)
    else if (app.git.log_grep) |g|
        (std.fmt.bufPrint(&cbuf, "filtering commits (message: {s})", .{g}) catch null)
    else if (app.git.log_path) |p|
        (std.fmt.bufPrint(&cbuf, "filtering commits (path: {s})", .{p}) catch null)
    else
        null;
    if (commit_filter) |line| {
        print(win, filter_row, 0, line, st.warning);
        filter_row += 1;
    }
}

fn drawFiles(win: vaxis.Window, app: *const app_mod.App) void {
    if (app.data.files.len == 0) {
        print(win, 0, 0, if (app.initial_load_pending) "Loading..." else "Working tree clean", styles().muted);
        return;
    }
    if (app.tree_view) return drawFileTree(win, app);
    const visible_count = app.visibleFileCount();
    if (visible_count == 0) {
        print(win, 0, 0, "No files match filter", styles().muted);
        return;
    }
    const start = app.listScroll(.files);
    var row: u16 = 0;
    var ordinal: usize = 0;
    for (app.data.files, 0..) |file, idx| {
        if (!app.fileMatchesFilter(file)) continue;
        if (ordinal < start) {
            ordinal += 1;
            continue;
        }
        if (row >= win.height) break;
        var base = styles().normal;
        // Cursor is tracked by data index (file_index); the range is in visible-
        // ordinal space (what activeListSelected uses), so range-check `ordinal`.
        const sel = rowSel(app, .files, ordinal, idx == app.file_index, app.focus == .files);
        applySel(&base, sel);
        if (sel != .none) fillRow(win, row, base);
        // The two short-status columns are colored independently:
        // the index/staged column green, the worktree/unstaged column red — so a
        // half-staged "MM" shows one green M and one red M.
        var col = printSpan(win, row, 0, file.short_status[0..1], statusCharStyle(file.short_status[0], true, file.conflict, base));
        col = printSpan(win, row, col, file.short_status[1..2], statusCharStyle(file.short_status[1], false, file.conflict, base));
        col = printSpan(win, row, col, " ", base);
        // On the focused selection the unstaged red is illegible against the
        // blue highlight, so draw that filename in the legible `selected_fg`
        // instead; every other case keeps its status colour. The red status
        // letter in the column above still marks the file as unstaged.
        const path_style = if (file.conflict)
            withFg(base, ui_theme.warning)
        else if (file.has_unstaged)
            withFg(base, if (sel == .active) ui_theme.selected_fg else ui_theme.unstaged)
        else if (file.has_staged)
            withFg(base, ui_theme.staged)
        else
            base;
        if (file.previous_path) |previous| {
            col = printSpan(win, row, col, previous, path_style);
            col = printSpan(win, row, col, " -> ", base);
            _ = printSpan(win, row, col, file.path, path_style);
        } else {
            _ = printSpan(win, row, col, file.path, path_style);
        }
        ordinal += 1;
        row += 1;
    }
}

/// Style for one of the two `git status` short-status columns. The index
/// (staged) column is green, the worktree (unstaged) column red; untracked '?'
/// is red, a blank is muted, and a conflicted file is the warning color.
/// Preserves `base`'s background/bold so selection highlighting is kept.
fn statusCharStyle(c: u8, is_index: bool, conflict: bool, base: vaxis.Style) vaxis.Style {
    if (conflict) return withFg(base, ui_theme.warning);
    if (c == ' ') return dimmed(base);
    if (c == '?') return withFg(base, ui_theme.unstaged);
    return withFg(base, if (is_index) ui_theme.staged else ui_theme.unstaged);
}

/// Draw a tree row's indentation and — for a directory — its collapse glyph and
/// name (the synthetic root, an empty path, shows as "/"). Returns the column a
/// file row should continue from (directory rows are fully drawn here).
fn drawTreeRowPrefix(win: vaxis.Window, row: u16, base: vaxis.Style, tr: filetree.Row) u16 {
    const indent: usize = @min(@as(usize, tr.depth) * 2, indent_spaces.len);
    var col = printSpan(win, row, 0, indent_spaces[0..indent], base);
    if (tr.is_dir) {
        col = printGlyph(win, row, col, if (tr.collapsed) glyph_collapsed else glyph_expanded, withFg(base, 12));
        col = printSpan(win, row, col, " ", base);
        if (tr.path.len == 0) {
            _ = printSpan(win, row, col, "/", withFg(base, 12));
        } else {
            // Display the segment(s) below the parent — for a compressed chain
            // this is the whole "a/b/c", otherwise just the directory name.
            col = printSpan(win, row, col, tr.path[tr.name_off..], withFg(base, 12));
            _ = printSpan(win, row, col, "/", withFg(base, 12));
        }
    }
    return col;
}

fn drawFileTree(win: vaxis.Window, app: *const app_mod.App) void {
    if (app.files_tree.rows.len == 0) {
        print(win, 0, 0, "No files match filter", styles().muted);
        return;
    }
    const start = app.listScroll(.files);
    var row: u16 = 0;
    var i = start;
    while (i < app.files_tree.rows.len and row < win.height) : ({
        i += 1;
        row += 1;
    }) {
        const tr = app.files_tree.rows[i];
        var base = styles().normal;
        const sel = rowSel(app, .files, i, i == app.files_tree.cursor, app.focus == .files);
        applySel(&base, sel);
        if (sel != .none) fillRow(win, row, base);

        var col = drawTreeRowPrefix(win, row, base, tr);
        if (tr.is_dir) continue;

        const file = app.data.files[tr.file_index];
        // Two status columns colored independently, like the flat list.
        col = printSpan(win, row, col, file.short_status[0..1], statusCharStyle(file.short_status[0], true, file.conflict, base));
        col = printSpan(win, row, col, file.short_status[1..2], statusCharStyle(file.short_status[1], false, file.conflict, base));
        col = printSpan(win, row, col, " ", base);
        const name_fg: u8 = if (file.conflict) ui_theme.warning else if (file.has_unstaged) ui_theme.unstaged else ui_theme.staged;
        _ = printSpan(win, row, col, std.fs.path.basename(tr.path), withFg(base, name_fg));
    }
}

fn drawBranches(win: vaxis.Window, app: *const app_mod.App) void {
    // Sub-commits drill: the Branches panel shows the ref's commits, or (one
    // level deeper) the selected commit's files.
    if (app.branch_commits_active) {
        if (app.branchFilesActive()) {
            const patch_active = patch_mod.branchFilesPatchCount(app) > 0;
            if (app.tree_view) return drawCommitFileTree(win, app, app.branch_files, &app.branch_tree, .branches, patch_active);
            return drawCommitFiles(win, app, app.branch_files, app.branch_file_index, .branches, patch_active);
        }
        if (app.branch_commits.len == 0) {
            print(win, 0, 0, "No commits", styles().muted);
            return;
        }
        return drawCommitRows(win, app, app.branch_commits, app.branch_commit_index, .branches);
    }
    if (app.branches_tab == .tags) return drawTags(win, app);
    // Remotes tab, level 0: the list of remotes (drills into branches on enter).
    if (app.remotesListActive()) return drawRemotesList(win, app);

    var selected: usize = app.branch_index;
    // Both the Local tab and a drilled remote honour the `/` name filter: the
    // scroll, `selected` and `idx` below are visible ordinals over the matching
    // branches, mapped back to the raw list per row.
    const local = !app.remoteDrillActive();
    if (app.remoteDrillActive()) {
        if (app.drilledRemoteRange() == null) {
            print(win, 0, 0, if (app.initial_load_pending) "Loading..." else "No remote branches", styles().muted);
            return;
        }
        selected = app.remoteBranchVisibleOrdinal();
    }
    const total = if (local) app.visibleBranchCount() else app.visibleRemoteBranchCount();
    if (total == 0) {
        const empty_label = if (app.initial_load_pending)
            "Loading..."
        else if ((local and app.branch_filter.len > 0) or (!local and app.remote_branch_filter.len > 0))
            "No matching branches"
        else
            "No branches";
        print(win, 0, 0, empty_label, styles().muted);
        return;
    }
    const start = app.listScroll(.branches);
    const now = app.now_unix;
    var row: u16 = 0;
    var idx = start;
    while (idx < total and row < win.height) : ({
        idx += 1;
        row += 1;
    }) {
        const branch = if (local)
            app.data.branches[app.rawBranchIndex(idx).?]
        else
            app.data.remote_branches[app.rawRemoteBranchIndex(idx).?];
        // '*' = the checked-out branch; a coloured ◆ = the diffing-mode base,
        // kept visible while navigating away to pick the other side (it wins
        // the marker slot; the current branch keeps its green styling).
        const diffbase = app.diff_base != null and std.mem.eql(u8, app.diff_base.?, branch.name);
        const marker: u8 = if (branch.current) '*' else ' ';

        const base = blk: {
            var s = if (branch.current) styles().staged else styles().normal;
            const sel = rowSel(app, .branches, idx, idx == selected, app.focus == .branches);
            applySel(&s, sel);
            if (sel != .none) fillRow(win, row, s);
            break :blk s;
        };

        var end: u16 = 0;
        // Local branches lead with a compact "time ago" recency column (green
        // for the current branch, cyan otherwise).
        if (app.branches_tab == .local) {
            var rbuf: [8]u8 = undefined;
            const rec = recencyStr(&rbuf, branch.commit_time, now);
            const pad: usize = if (rec.len < 3) 3 - rec.len else 0;
            end = printSpan(win, row, end, indent_spaces[0..pad], base);
            end = printSpan(win, row, end, rec, withFg(base, if (branch.current) ui_theme.staged else ui_theme.accent));
            end = printSpan(win, row, end, " ", base);
        }

        var buf: [512]u8 = undefined;
        if (diffbase) {
            end = printGlyph(win, row, end, glyph_diff_base, withFg(base, ui_theme.header));
            const line = std.fmt.bufPrint(&buf, " {s}", .{branch.name}) catch branch.name;
            end = printSpan(win, row, end, line, base);
        } else {
            const line = std.fmt.bufPrint(&buf, "{c} {s}", .{ marker, branch.name }) catch branch.name;
            end = printSpan(win, row, end, line, base);
        }

        // A branch another worktree has checked out says so: git will not
        // delete or check it out here while that worktree holds it.
        if (app.branches_tab == .local and !branch.current and app.branchHeldElsewhere(branch.name)) {
            end = printSpan(win, row, end, " ", base);
            end = printSpan(win, row, end, "(worktree)", dimmed(base));
        }

        // The Remotes tab shows just the ref name. Local branches show their
        // tracking status: ahead/behind (per-branch), in-sync (✓), or gone — and
        // the upstream ref only when it isn't the obvious origin/<same-name>.
        if (app.branches_tab == .local) {
            if (branch.upstream_gone) {
                end = printSpan(win, row, end, " ", base);
                end = printSpan(win, row, end, "(gone)", withFg(base, ui_theme.unstaged));
            } else if (branch.upstream) |upstream| {
                if (!upstreamIsDefault(branch.name, upstream)) {
                    end = printSpan(win, row, end, " ", base);
                    end = printGlyph(win, row, end, glyph_to_branch, dimmed(base));
                    end = printSpan(win, row, end, " ", base);
                    end = printSpan(win, row, end, upstream, dimmed(base));
                }
                end = printSpan(win, row, end, " ", base);
                end = drawBranchStatus(win, row, end, base, true, branch.ahead, branch.behind);
            }

            // Pull/merge request status (from `gh`/`glab`), after the sync
            // status: a state-coloured "#<number> - <State>" — green Open,
            // yellow Draft, purple Merged, red Closed — so the PR reads clearly.
            if (app.branchPr(branch.name)) |pr| {
                var pbuf: [32]u8 = undefined;
                const word = switch (pr.state) {
                    .open => "Open",
                    .draft => "Draft",
                    .merged => "Merged",
                    .closed => "Closed",
                };
                const label = std.fmt.bufPrint(&pbuf, " #{d} - {s}", .{ pr.number, word }) catch "";
                const fg = switch (pr.state) {
                    .open => ui_theme.staged,
                    .draft => ui_theme.warning,
                    .merged => ui_theme.header,
                    .closed => ui_theme.unstaged,
                };
                end = printSpan(win, row, end, label, withFg(base, fg));
            }
        }
    }
}

/// Compact "time ago" for a commit unix timestamp `ts` relative to `now`, into
/// `buf` (e.g. "5s", "3m", "2h", "4d", "6w", "2M", "1y"). Empty when `ts` is
/// unknown. Mirrors git's `--date=relative` rounding (rounds to the nearest
/// unit, switching units at 90s/90m/36h/14d/70d/365d) rather than truncating —
/// so e.g. a ~2-year-old commit reads "2y", not "1y". Capital M is months,
/// lowercase m is minutes.
fn recencyStr(buf: []u8, ts: i64, now: i64) []const u8 {
    if (ts <= 0) return "";
    const p = struct {
        fn f(b: []u8, n: i64, unit: []const u8) []const u8 {
            return std.fmt.bufPrint(b, "{d}{s}", .{ n, unit }) catch "";
        }
    }.f;
    var d: i64 = if (now > ts) now - ts else 0;
    if (d < 90) return p(buf, d, "s");
    d = @divFloor(d + 30, 60); // minutes (rounded)
    if (d < 90) return p(buf, d, "m");
    d = @divFloor(d + 30, 60); // hours
    if (d < 36) return p(buf, d, "h");
    d = @divFloor(d + 12, 24); // days
    if (d < 14) return p(buf, d, "d");
    if (d < 70) return p(buf, @divFloor(d + 3, 7), "w");
    if (d < 365) return p(buf, @divFloor(d + 15, 30), "M");
    // Years from total months, accounting for 365.25 days/year (git's formula).
    const total_months = @divFloor(d * 12 * 100 + 91500, 36525);
    return p(buf, @divFloor(total_months, 12), "y");
}

/// Whether `upstream` is the obvious default for `name` — `origin/<same-name>` —
/// so its display can be elided. A differently-named ref or a non-origin remote
/// is still shown (it's information the bare status can't convey).
fn upstreamIsDefault(name: []const u8, upstream: []const u8) bool {
    const slash = std.mem.indexOfScalar(u8, upstream, '/') orelse return false;
    return std.mem.eql(u8, upstream[0..slash], "origin") and std.mem.eql(u8, upstream[slash + 1 ..], name);
}

/// Remotes tab, level 0: the list of remotes with their branch counts. <enter>
/// drills into the selected remote's branches.
fn drawRemotesList(win: vaxis.Window, app: *const app_mod.App) void {
    if (app.data.remotes.len == 0) {
        print(win, 0, 0, if (app.initial_load_pending) "Loading..." else "No remotes", styles().muted);
        return;
    }
    const start = app.listScroll(.branches);
    var row: u16 = 0;
    var idx = start;
    while (idx < app.data.remotes.len and row < win.height) : ({
        idx += 1;
        row += 1;
    }) {
        const remote = app.data.remotes[idx];
        var base = styles().normal;
        const sel = rowSel(app, .branches, idx, idx == app.remotes_index, app.focus == .branches);
        applySel(&base, sel);
        if (sel != .none) fillRow(win, row, base);
        const col = printSpan(win, row, 0, remote.name, base);
        var buf: [16]u8 = undefined;
        const count = std.fmt.bufPrint(&buf, " ({d})", .{app.remoteBranchCount(remote.name)}) catch "";
        _ = printSpan(win, row, col, count, withFg(base, ui_theme.accent));
    }
}

fn drawTags(win: vaxis.Window, app: *const app_mod.App) void {
    // The Tags tab honours the `/` name filter: the scroll, `tag_index` and the
    // row index below are visible ordinals over the matching tags.
    const total = app.visibleTagCount();
    if (total == 0) {
        const empty_label = if (app.initial_load_pending or app.tags_loading)
            "Loading..."
        else if (app.tag_filter.len > 0)
            "No matching tags"
        else
            "No tags";
        print(win, 0, 0, empty_label, styles().muted);
        return;
    }
    // Align every subject into one column at the widest tag name (+2 gap), so
    // the annotations line up instead of starting at a ragged edge. Tag names
    // are git refs (ASCII, no spaces), so byte length is their display width.
    // Measure only the matching tags, so the filtered view aligns to itself.
    var name_w: usize = 0;
    for (app.data.tags) |t| {
        if (app.tagMatchesFilter(t)) name_w = @max(name_w, t.name.len);
    }
    const subj_col: u16 = @intCast(@min(name_w + 2, @as(usize, win.width)));
    const start = app.listScroll(.branches);
    var row: u16 = 0;
    var idx = start;
    while (idx < total and row < win.height) : ({
        idx += 1;
        row += 1;
    }) {
        const tag = app.data.tags[app.rawTagIndex(idx).?];
        // Tag name in the default colour, its annotation/subject dimmed so the
        // name stands out (the row's selection background still spans both).
        var base = styles().normal;
        const sel = rowSel(app, .branches, idx, idx == app.tag_index, app.focus == .branches);
        applySel(&base, sel);
        if (sel != .none) fillRow(win, row, base);
        _ = printSpan(win, row, 0, tag.name, base);
        if (tag.subject.len > 0) {
            _ = printSpan(win, row, subj_col, tag.subject, withFg(base, ui_theme.tag));
        }
    }
}

fn drawWorktrees(win: vaxis.Window, app: *const app_mod.App) void {
    if (app.data.worktrees.len == 0) {
        print(win, 0, 0, "No worktrees", styles().muted);
        return;
    }
    // Worktrees are a Files-panel subtab, so follow the Files list's scroll (not
    // the Branches panel's) — otherwise navigating past the visible rows moves
    // the selection without scrolling the list into view.
    const start = app.listScroll(.files);
    var row: u16 = 0;
    var idx = start;
    while (idx < app.data.worktrees.len and row < win.height) : ({
        idx += 1;
        row += 1;
    }) {
        const wt = app.data.worktrees[idx];
        var buf: [512]u8 = undefined;
        const marker: u8 = if (wt.is_current) '*' else ' ';
        const name = std.fs.path.basename(wt.path);
        const line = std.fmt.bufPrint(&buf, "{c} {s} [{s}]", .{ marker, name, wt.branch }) catch wt.path;
        drawSelectable(win, row, line, if (wt.is_current) styles().staged else styles().normal, rowSel(app, .files, idx, idx == app.worktree_index, app.focus == .files));
    }
}

fn drawSubmodules(win: vaxis.Window, app: *const app_mod.App) void {
    if (app.data.submodules.len == 0) {
        print(win, 0, 0, "No submodules", styles().muted);
        return;
    }
    // Submodules are a Files-panel subtab, so follow the Files list's scroll (see
    // drawWorktrees).
    const start = app.listScroll(.files);
    var row: u16 = 0;
    var idx = start;
    while (idx < app.data.submodules.len and row < win.height) : ({
        idx += 1;
        row += 1;
    }) {
        const sm = app.data.submodules[idx];
        var buf: [512]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{c} {s}", .{ sm.status, sm.path }) catch sm.path;
        const style = switch (sm.status) {
            '-' => styles().muted,
            '+', 'U' => styles().warning,
            else => styles().normal,
        };
        drawSelectable(win, row, line, style, rowSel(app, .files, idx, idx == app.submodule_index, app.focus == .files));
    }
}

/// Render a commit-files list (drilled into a commit) in `panel_focus` — either
/// the Commits panel or the Branches drill, each with its own `files`/`selected`.
/// `patch_active` is true when the in-progress patch belongs to this view's
/// commit, so the '+' markers reflect this commit rather than another's.
fn drawCommitFiles(win: vaxis.Window, app: *const app_mod.App, files: []const model.CommitFile, selected: usize, panel_focus: model.Focus, patch_active: bool) void {
    if (files.len == 0) {
        print(win, 0, 0, "No files in this commit", styles().muted);
        return;
    }
    const start = app.listScroll(panel_focus);
    const focused = app.focus == panel_focus;
    var row: u16 = 0;
    var idx = start;
    while (idx < files.len and row < win.height) : ({
        idx += 1;
        row += 1;
    }) {
        const file = files[idx];
        var buf: [512]u8 = undefined;
        // A leading '+' marks files added to this commit's custom patch.
        const in_patch = patch_active and patch_mod.patchHasFile(app, file.path);
        const marker: u8 = if (in_patch) '+' else ' ';
        const line = std.fmt.bufPrint(&buf, "{c}{c} {s}", .{ marker, file.status, file.path }) catch file.path;
        const style = if (in_patch) styles().staged else switch (file.status) {
            'A' => styles().added,
            'M', 'R' => styles().hash,
            'D' => styles().removed,
            else => styles().normal,
        };
        drawSelectable(win, row, line, style, rowSel(app, panel_focus, idx, idx == selected, focused));
    }
}

/// Foreground colour index for a commit-file row by its status letter, or null
/// to keep the default text colour.
fn commitFileFg(status: u8) ?u8 {
    return switch (status) {
        'A' => ui_theme.added,
        'M', 'R' => ui_theme.hash,
        'D' => ui_theme.removed,
        else => null,
    };
}

/// Tree-view rendering of a commit/branch drill's files (mirrors `drawFileTree`
/// but over `model.CommitFile`, whose single status letter colours the row).
fn drawCommitFileTree(win: vaxis.Window, app: *const app_mod.App, files: []const model.CommitFile, tree: *const app_mod.TreeState, panel_focus: model.Focus, patch_active: bool) void {
    if (tree.rows.len == 0) {
        print(win, 0, 0, "No files in this commit", styles().muted);
        return;
    }
    const start = app.listScroll(panel_focus);
    const focused = app.focus == panel_focus;
    var row: u16 = 0;
    var i = start;
    while (i < tree.rows.len and row < win.height) : ({
        i += 1;
        row += 1;
    }) {
        const tr = tree.rows[i];
        var base = styles().normal;
        const sel = rowSel(app, panel_focus, i, i == tree.cursor, focused);
        applySel(&base, sel);
        if (sel != .none) fillRow(win, row, base);

        var col = drawTreeRowPrefix(win, row, base, tr);
        if (tr.is_dir) continue;

        const file = files[tr.file_index];
        // A leading '+' marks files added to this commit's custom patch.
        const in_patch = patch_active and patch_mod.patchHasFile(app, file.path);
        const fg = if (in_patch) withFg(base, ui_theme.staged) else if (commitFileFg(file.status)) |c| withFg(base, c) else base;
        if (in_patch) col = printSpan(win, row, col, "+", withFg(base, ui_theme.staged));
        col = printSpan(win, row, col, &[_]u8{file.status}, fg);
        col = printSpan(win, row, col, " ", base);
        _ = printSpan(win, row, col, std.fs.path.basename(tr.path), fg);
    }
}

/// The 256-colour palette index for an author name lives in `model` now (shared
/// with the inline commit graph); `model.author_palette` documents the palette.
fn authorColorIndex(name: []const u8) u8 {
    return model.authorColorIndex(name);
}

/// A stable colour for an author name, for the Commits-panel initials.
fn authorColor(name: []const u8) vaxis.Color {
    return .{ .index = authorColorIndex(name) };
}

/// Rewrite each sentinel-wrapped author name (`\x1f<name>\x1f`, emitted by the
/// graph log format) into a per-author 256-colour SGR span, so every author
/// shows in its own palette colour in the `ctrl+l` graph viewer — matching the
/// initials in the Commits panel. Returns a freshly-allocated buffer; the caller
/// owns it and should free the input separately. On any allocation failure the
/// error propagates and the caller keeps the untouched original.
fn recolorGraphAuthors(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] != 0x1f) {
            try out.append(alloc, raw[i]);
            i += 1;
            continue;
        }
        // Author span: bytes between this sentinel and the next.
        const end = std.mem.indexOfScalarPos(u8, raw, i + 1, 0x1f) orelse {
            // Unmatched sentinel (shouldn't happen): drop it, emit the rest.
            try out.appendSlice(alloc, raw[i + 1 ..]);
            i = raw.len;
            break;
        };
        const name = raw[i + 1 .. end];
        var esc: [16]u8 = undefined;
        try out.appendSlice(alloc, try std.fmt.bufPrint(&esc, "\x1b[38;5;{d}m", .{authorColorIndex(name)}));
        try out.appendSlice(alloc, name);
        try out.appendSlice(alloc, "\x1b[39m");
        i = end + 1;
    }
    return out.toOwnedSlice(alloc);
}

/// The compact author tag: two words → one leading char each; one word → its
/// first two chars (codepoint-aware). Written into `buf`; empty for a blank name.
fn authorInitials(name: []const u8, buf: *[8]u8) []const u8 {
    const trimmed = std.mem.trim(u8, name, " \t");
    if (trimmed.len == 0) return "";
    var it = std.mem.tokenizeScalar(u8, trimmed, ' ');
    const first = it.next() orelse return "";
    const a = firstCodepoint(first);
    @memcpy(buf[0..a.len], a);
    var n = a.len;
    const rest = if (it.next()) |second| second else first[a.len..];
    const b = firstCodepoint(rest);
    @memcpy(buf[n .. n + b.len], b);
    n += b.len;
    return buf[0..n];
}

/// The first UTF-8 codepoint of `s` as a byte slice (or `s` if it is short /
/// malformed).
fn firstCodepoint(s: []const u8) []const u8 {
    if (s.len == 0) return s;
    const len = std.unicode.utf8ByteSequenceLength(s[0]) catch 1;
    return s[0..@min(len, s.len)];
}

/// The byte ranges of a leading Conventional-Commits prefix `type(scope)!: ` in
/// `s`, or null when it doesn't match. `scope` spans `[type_end, scope_end)`
/// (empty when absent); the breaking `!` (when present) sits at `scope_end`; the
/// `: ` separator spans `[colon_start, colon_end)`; the description follows.
fn conventionalPrefix(s: []const u8) ?struct { type_end: usize, scope_end: usize, bang: bool, colon_start: usize, colon_end: usize } {
    var i: usize = 0;
    while (i < s.len and std.ascii.isAlphabetic(s[i])) : (i += 1) {}
    if (i == 0) return null; // no type
    const type_end = i;
    var scope_end = i;
    if (i < s.len and s[i] == '(') {
        const close = std.mem.indexOfScalarPos(u8, s, i + 1, ')') orelse return null;
        scope_end = close + 1; // include the parentheses
        i = scope_end;
    }
    var bang = false;
    if (i < s.len and s[i] == '!') {
        bang = true;
        i += 1;
    }
    // Conventional Commits requires the ": " separator.
    if (i + 1 >= s.len or s[i] != ':' or s[i + 1] != ' ') return null;
    return .{ .type_end = type_end, .scope_end = scope_end, .bang = bang, .colon_start = i, .colon_end = i + 2 };
}

/// Draw a commit subject, colouring a leading Conventional-Commits prefix when
/// enabled: type in accent, scope muted, breaking `!` red, the description in
/// the base colour. Plain draw otherwise (including non-conventional subjects).
fn printCommitSubject(win: vaxis.Window, row: u16, col: u16, subject: []const u8, base: vaxis.Style, highlight: bool) void {
    const p = if (highlight) conventionalPrefix(subject) else null;
    const cc = p orelse {
        _ = printSpan(win, row, col, subject, base);
        return;
    };
    var c = printSpan(win, row, col, subject[0..cc.type_end], withFg(base, ui_theme.accent));
    if (cc.scope_end > cc.type_end) c = printSpan(win, row, c, subject[cc.type_end..cc.scope_end], dimmed(base));
    if (cc.bang) c = printSpan(win, row, c, "!", withFg(base, ui_theme.removed));
    c = printSpan(win, row, c, subject[cc.colon_start..cc.colon_end], dimmed(base));
    _ = printSpan(win, row, c, subject[cc.colon_end..], base);
}

/// Render a commit list (`commits`, `selected` index) into `panel` — shared by
/// the Commits panel and the Branches-panel sub-commits drill.
/// Encode one codepoint and draw it with `fg`/`bold` over `base` (keeping the
/// row's background), returning the advanced column.
fn drawGraphCodepoint(win: vaxis.Window, row: u16, col: u16, cp: u21, base: vaxis.Style, fg: u8, bold: bool) u16 {
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(cp, &buf) catch return col;
    var st = base;
    st.fg = .{ .index = fg };
    if (bold) st.bold = true;
    return printSpan(win, row, col, buf[0..len], st);
}

fn drawCommitRows(win: vaxis.Window, app: *const app_mod.App, commits: []const model.Commit, selected: usize, panel_focus: model.Focus) void {
    const start = app.listScroll(panel_focus);
    const focused = app.focus == panel_focus;
    // The inline commit graph is drawn only for the main Commits list (not the
    // reflog/divergence tabs or the Branches sub-commits drill).
    const graph = if (panel_focus == .commits and app.commits_tab == .commits and app.inlineGraphVisible())
        app.inline_graph
    else
        null;
    const sel_hash: []const u8 = if (graph != null and commits.len > 0) commits[@min(selected, commits.len - 1)].hash else "";
    var row: u16 = 0;
    var idx = start;
    while (idx < commits.len and row < win.height) : ({
        idx += 1;
        row += 1;
    }) {
        const commit = commits[idx];
        // A leading marker flags commits copied to the cherry-pick clipboard;
        // a 'B' flags the commit marked as the base for a rebase --onto; a ◆
        // flags the diffing-mode base, so the marked ref stays visible while
        // navigating away from it.
        const copied = app.isCommitCopied(commit.hash);
        const marked = app.isMarkedBase(commit.hash);
        const diffbase = app.diff_base != null and std.mem.eql(u8, app.diff_base.?, commit.hash);
        const marker: u8 = if (marked) 'B' else if (copied) '*' else ' ';

        // The selection background/bold spans the whole row; the short hash is
        // coloured on its own (yellow, or the marker's colour) while the subject
        // keeps the default text colour — the familiar `git log --oneline` look.
        var base = styles().normal;
        const sel = rowSel(app, panel_focus, idx, idx == selected, focused);
        applySel(&base, sel);
        if (sel != .none) fillRow(win, row, base);

        // Hash colour: the cherry-pick/rebase markers win; then the Divergence
        // tab's ahead(↑)/behind(↓) tint (green/red); otherwise the push state
        // (unpushed = red, pushed/none = the usual `git log` hash colour) so
        // commits ahead of the remote stand out at a glance.
        const hash_fg = if (marked)
            ui_theme.warning
        else if (diffbase)
            ui_theme.header
        else if (copied)
            ui_theme.staged
        else if (commit.divergence == .ahead)
            ui_theme.staged
        else if (commit.divergence == .behind)
            ui_theme.unstaged
        else switch (commit.status) {
            .unpushed => ui_theme.unstaged,
            .pushed, .none => ui_theme.hash,
        };
        var col: u16 = 0;
        // Inline commit graph prefix: render this commit's pipe row (two columns
        // per lane) before the hash/subject. The selected commit's lanes light up
        // bold-white, driven by `sel_hash`/the previous row's hash.
        if (graph) |g| {
            if (idx < g.sets.len) {
                var cells: [graphlanes_mod.max_lanes]graphlanes_mod.RenderCell = undefined;
                const prev_hash: []const u8 = if (idx > 0) commits[idx - 1].hash else "";
                const n = graphlanes_mod.renderRow(g.sets[idx], sel_hash, prev_hash, app.isHeadCommit(commit.hash), &cells);
                for (cells[0..n]) |gc| {
                    col = drawGraphCodepoint(win, row, col, gc.a, base, gc.a_fg, gc.a_bold);
                    col = drawGraphCodepoint(win, row, col, gc.b, base, gc.b_fg, gc.b_bold);
                }
                col = printSpan(win, row, col, " ", base); // gap before the hash
            }
        }
        // On the Divergence tab, lead the row with ↑ (ahead, to push) / ↓
        // (behind, to pull) so which side each commit is on reads at a glance.
        if (commit.divergence != .none) {
            const arrow = if (commit.divergence == .ahead) "\u{2191}" else "\u{2193}";
            col = printSpan(win, row, col, arrow, withFg(base, hash_fg));
            col = printSpan(win, row, col, " ", base);
        }
        var buf: [80]u8 = undefined;
        if (diffbase and !marked) {
            // The diffing base leads with a coloured diamond instead of a letter.
            col = printGlyph(win, row, col, glyph_diff_base, withFg(base, ui_theme.header));
            const head = std.fmt.bufPrint(&buf, "{s} ", .{commit.short_hash}) catch "";
            col = printSpan(win, row, col, head, withFg(base, hash_fg));
        } else {
            const head = std.fmt.bufPrint(&buf, "{c}{s} ", .{ marker, commit.short_hash }) catch "";
            col = printSpan(win, row, col, head, withFg(base, hash_fg));
        }

        // The author's initials in a stable per-author colour, padded to a
        // two-cell column so the subjects still line up.
        var ini_buf: [8]u8 = undefined;
        const initials = authorInitials(commit.author, &ini_buf);
        if (initials.len > 0) {
            var author_style = base;
            author_style.fg = authorColor(commit.author);
            const author_start = col;
            // `printSpan` (static glyph table) — not `printGlyph` with a slice
            // into the stack `ini_buf`, whose grapheme would dangle by flush.
            col = printSpan(win, row, col, initials, author_style);
            while (col < author_start + 2) col = printSpan(win, row, col, " ", base);
            col = printSpan(win, row, col, " ", base);
        }
        printCommitSubject(win, row, col, commit.subject, base, app.config.highlight_conventional_commits);
    }
}

fn drawRebasePlan(win: vaxis.Window, app: *const app_mod.App) void {
    const plan = app.rebase_plan orelse return;
    const start = app.listScroll(.commits);
    var row: u16 = 0;
    var idx = start;
    while (idx < plan.len and row < win.height) : ({
        idx += 1;
        row += 1;
    }) {
        const e = plan[idx];
        var base = styles().normal;
        const sel: Sel = if (idx == app.rebase_plan_index)
            selOf(true, app.focus == .commits)
        else if (rebaseplan_mod.inRange(app, idx))
            .inactive
        else
            .none;
        applySel(&base, sel);
        if (sel != .none) fillRow(win, row, base);
        // The action label is coloured by kind: drop dim, squash/fixup warning,
        // edit accent, pick normal. The hash stays the log yellow.
        const act = e.action;
        const act_fg: u8 = switch (act) {
            .pick => ui_theme.added,
            .drop => ui_theme.removed,
            .squash, .fixup => ui_theme.warning,
            .edit => ui_theme.accent,
        };
        var buf: [16]u8 = undefined;
        const head = std.fmt.bufPrint(&buf, "{s} ", .{act.label()}) catch "";
        var col = printSpan(win, row, 0, head, withFg(base, act_fg));
        col = printSpan(win, row, col, e.short_hash, withFg(base, ui_theme.hash));
        col = printSpan(win, row, col, " ", base);
        _ = printSpan(win, row, col, e.subject, base);
    }
}

fn drawCommits(win: vaxis.Window, app: *const app_mod.App) void {
    // The interactive-rebase editor takes over the Commits panel while active.
    if (app.mode == .rebase_plan) return drawRebasePlan(win, app);
    // The Commits panel's own commit-files drill (not the Branches one).
    if (app.commitsFilesActive()) {
        const patch_active = patch_mod.commitFilesPatchCount(app) > 0;
        if (app.tree_view) return drawCommitFileTree(win, app, app.commit_files, &app.commit_tree, .commits, patch_active);
        return drawCommitFiles(win, app, app.commit_files, app.commit_file_index, .commits, patch_active);
    }
    const commits = app.activeCommits();
    if (commits.len == 0) {
        const empty_label = if (app.initial_load_pending)
            "Loading..."
        else switch (app.commits_tab) {
            .reflog => "No reflog entries",
            .divergence => "In sync with upstream (or no upstream)",
            .commits => "No commits",
        };
        print(win, 0, 0, empty_label, styles().muted);
        return;
    }
    drawCommitRows(win, app, commits, app.activeCommitIndex(), .commits);
}

fn drawStash(win: vaxis.Window, app: *const app_mod.App) void {
    if (app.data.stash.len == 0) {
        print(win, 0, 0, if (app.initial_load_pending) "Loading..." else "No stash entries", styles().muted);
        return;
    }
    const start = app.listScroll(.stash);
    var row: u16 = 0;
    var idx = start;
    while (idx < app.data.stash.len and row < win.height) : ({
        idx += 1;
        row += 1;
    }) {
        const entry = app.data.stash[idx];
        var buf: [512]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{s} {s}", .{ entry.selector, entry.message }) catch entry.message;
        drawSelectable(win, row, line, styles().normal, rowSel(app, .stash, idx, idx == app.stash_index, app.focus == .stash));
    }
}

// --- Status-panel "about" splash (banner + repo info + a rotating donut) ---

/// The app version, sourced from `build.zig.zon` at build time so it can't drift.

/// 5-row block-font glyphs (each 5 columns, `#` = filled) for the banner word.
fn bannerGlyph(c: u8) [5][]const u8 {
    return switch (c) {
        'Z' => .{ "#####", "   ##", "  ## ", " ##  ", "#####" },
        'I' => .{ " ### ", "  #  ", "  #  ", "  #  ", " ### " },
        'G' => .{ " ####", "#    ", "#  ##", "#   #", " ####" },
        'T' => .{ "#####", "  #  ", "  #  ", "  #  ", "  #  " },
        'Y' => .{ "#   #", " # # ", "  #  ", "  #  ", "  #  " },
        else => .{ "     ", "     ", "     ", "     ", "     " },
    };
}

const banner_word = "ZIGGITY";
const banner_rows = 5;
const banner_width = banner_word.len * 5 + (banner_word.len - 1); // glyphs + gaps

/// Build one banner row into `buf`, translating `#` to a full block. Returns the
/// UTF-8 slice; its display width is always `banner_width` columns.
fn buildBannerRow(buf: []u8, r: usize) []const u8 {
    var n: usize = 0;
    for (banner_word, 0..) |letter, li| {
        if (li > 0 and n < buf.len) {
            buf[n] = ' ';
            n += 1;
        }
        for (bannerGlyph(letter)[r]) |ch| {
            if (ch == '#') {
                if (n + 3 <= buf.len) {
                    @memcpy(buf[n .. n + 3], "\u{2588}"); // full block
                    n += 3;
                }
            } else if (n < buf.len) {
                buf[n] = ' ';
                n += 1;
            }
        }
    }
    return buf[0..n];
}

fn centerCol(width: u16, content: u16) u16 {
    return if (content >= width) 0 else (width - content) / 2;
}

/// Draw a centred, *selectable* splash text line on `row` and advance `row`.
/// The text is left-padded to its centred column into an App-owned buffer and
/// drawn via `drawDialogRow`, which registers it in the dialog-selection grid so
/// a mouse drag can copy it (banner rows and the donut are left unregistered, so
/// only these lines are selectable). Padding keeps the grid's column mapping
/// aligned with what's on screen.
fn aboutLine(win: vaxis.Window, app: *app_mod.App, row: *u16, slot: *usize, text: []const u8, style: vaxis.Style) void {
    defer row.* += 1;
    if (row.* >= win.height or slot.* >= app.about_bufs.len) return;
    const buf = &app.about_bufs[slot.*];
    slot.* += 1;
    const pad: usize = if (text.len >= win.width) 0 else (@as(usize, win.width) - text.len) / 2;
    var n: usize = 0;
    while (n < pad and n < buf.len) : (n += 1) buf[n] = ' ';
    const take = @min(text.len, buf.len - n);
    @memcpy(buf[n .. n + take], text[0..take]);
    n += take;
    drawDialogRow(win, app, row.*, buf[0..n], style);
}

/// Like `aboutLine`, but the text is also emitted as an OSC 8 hyperlink so
/// terminals that support it make `uri` clickable, while still being selectable
/// (registered in the dialog grid) for drag-to-copy. `uri` must be a stable
/// (static / App-owned) slice — vaxis keeps the link by reference until flush.
fn aboutUrlLine(win: vaxis.Window, app: *app_mod.App, row: *u16, slot: *usize, uri: []const u8, style: vaxis.Style) void {
    defer row.* += 1;
    if (row.* >= win.height or slot.* >= app.about_bufs.len) return;
    const buf = &app.about_bufs[slot.*];
    slot.* += 1;
    const pad: usize = if (uri.len >= win.width) 0 else (@as(usize, win.width) - uri.len) / 2;
    var n: usize = 0;
    while (n < pad and n < buf.len) : (n += 1) buf[n] = ' ';
    const take = @min(uri.len, buf.len - n);
    @memcpy(buf[n .. n + take], uri[0..take]);
    n += take;
    app.setDialogRow(row.*, buf[0..n]); // register for selection/copy
    // Record the clickable region so a plain click opens the browser directly.
    if (app.about_url_count < app.about_urls.len) {
        app.about_urls[app.about_url_count] = .{ .uri = uri, .row = row.*, .lo = pad, .hi = n };
        app.about_url_count += 1;
    }
    const hover = app.aboutRegionHovered(row.*, pad, n);

    // Draw the cells ourselves so the URL columns carry the hyperlink (and an
    // underline on hover); the padding columns are plain. Honour any live drag
    // selection's highlight.
    const sel = app.dialogRowSelection(row.*);
    var col: u16 = 0;
    while (col < n and col < win.width) : (col += 1) {
        const is_url = col >= pad;
        var cs = style;
        if (sel) |s| {
            if (col >= s.lo and col < s.hi) cs.bg = .{ .index = ui_theme.selected_bg };
        }
        if (is_url and hover) cs.ul_style = .single;
        win.writeCell(col, row.*, .{
            .char = .{ .grapheme = ascii_table[buf[col]][0..1], .width = 1 },
            .style = cs,
            .link = if (is_url) .{ .uri = uri } else .{},
        });
    }
}

/// The calendar year for `now_unix` (falls back to 2026 before the clock is set).
fn currentYear(now_unix: i64) u16 {
    if (now_unix <= 0) return 2026;
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(now_unix) };
    return es.getEpochDay().calculateYearDay().year;
}

fn drawAbout(win: vaxis.Window, app: *app_mod.App) void {
    const st = styles();
    if (win.width == 0 or win.height == 0) return;
    // Register this frame's selection grid over the panel; rows left unset stay
    // empty (non-selectable), so only the text lines below can be copied.
    app.beginDialogGrid(@intCast(@max(win.x_off, 0)), @intCast(@max(win.y_off, 0)), win.height);
    app.about_url_count = 0; // re-registered by aboutUrlLine below
    var row: u16 = 1;
    var slot: usize = 0;

    // Banner (only when there's vertical room for it plus the text below). Drawn
    // with `print`, not registered — the block art isn't worth selecting.
    if (win.height > banner_rows + 8 and win.width >= banner_width) {
        var buf: [256]u8 = undefined;
        var r: usize = 0;
        while (r < banner_rows) : (r += 1) {
            const line = buildBannerRow(&buf, r);
            print(win, row, centerCol(win.width, banner_width), line, withFg(styles().normal, ui_theme.accent));
            row += 1;
        }
        row += 1;
    }

    // Copyright / repository / version. Show a single year until the current
    // year moves past the start year, then a "start-end" range.
    const start_year = 2026;
    const year = currentYear(app.now_unix);
    var cbuf: [96]u8 = undefined;
    const copyright = if (year <= start_year)
        std.fmt.bufPrint(&cbuf, "Copyright {d} Simone Arpe", .{start_year}) catch "Copyright Simone Arpe"
    else
        std.fmt.bufPrint(&cbuf, "Copyright {d}-{d} Simone Arpe", .{ start_year, year }) catch "Copyright Simone Arpe";
    aboutLine(win, app, &row, &slot, copyright, st.normal);
    aboutUrlLine(win, app, &row, &slot, "https://github.com/simoarpe/ziggity", withFg(st.normal, ui_theme.accent));
    var vbuf: [96]u8 = undefined;
    var kbuf: [16]u8 = undefined;
    aboutLine(win, app, &row, &slot, std.fmt.bufPrint(&vbuf, "version {s}  ({s}: check for updates)", .{ updatecheck_mod.running_version, app.config.keymap.check_for_update.label(&kbuf) }) catch "version", st.normal);
    if (app.availableUpdate()) |v| {
        var ubuf: [96]u8 = undefined;
        aboutLine(win, app, &row, &slot, std.fmt.bufPrint(&ubuf, "{d}.{d}.{d} is available, see what's new:", .{ v.major, v.minor, v.patch }) catch "a new version is available:", st.header);
        aboutUrlLine(win, app, &row, &slot, updatecheck_mod.releases_url, withFg(st.normal, ui_theme.accent));
    }
    row += 1;

    // The repo status the user likes (from the loaded data, not the git preview).
    var sbuf: [128]u8 = undefined;
    aboutLine(win, app, &row, &slot, std.fmt.bufPrint(&sbuf, "On branch {s}", .{app.data.current_branch}) catch "", st.normal);
    if (app.data.upstream) |upstream| {
        const ahead = app.data.ahead orelse 0;
        const behind = app.data.behind orelse 0;
        if (ahead == 0 and behind == 0) {
            aboutLine(win, app, &row, &slot, std.fmt.bufPrint(&sbuf, "Up to date with {s}", .{upstream}) catch "", st.normal);
        } else {
            aboutLine(win, app, &row, &slot, std.fmt.bufPrint(&sbuf, "{s}: {d} ahead, {d} behind", .{ upstream, ahead, behind }) catch "", st.normal);
        }
    } else {
        aboutLine(win, app, &row, &slot, "No upstream configured", st.normal);
    }
    aboutLine(win, app, &row, &slot, std.fmt.bufPrint(&sbuf, "{d} changed  ({d} staged, {d} unstaged)", .{ app.data.files.len, app.data.stagedCount(), app.data.unstagedCount() }) catch "", st.normal);
    aboutLine(win, app, &row, &slot, std.fmt.bufPrint(&sbuf, "{d} branches  {d} stashes", .{ app.data.branches.len, app.data.stash.len }) catch "", st.normal);
    row += 1;

    // A clickable support line above the donut, styled to stand out from the
    // plain repo-status lines: a bold magenta call to action and a bold accent
    // URL (which also underlines on hover).
    const support_label: vaxis.Style = .{ .fg = .{ .index = ui_theme.header }, .bold = true };
    const support_url: vaxis.Style = .{ .fg = .{ .index = ui_theme.accent }, .bold = true };
    aboutLine(win, app, &row, &slot, "Consider supporting ziggity's development", support_label);
    aboutUrlLine(win, app, &row, &slot, "https://ko-fi.com/simoarpe", support_url);

    // Keep the pointer-over-any-URL flag current for the hover-repaint gate.
    app.about_url_hovered = app.hoveringAboutUrl();

    // The donut fills whatever vertical space is left (unregistered rows).
    const donut_top = row + 1;
    if (win.height > donut_top + 6) {
        drawDonut(win, donut_top, win.width, win.height - donut_top, app.anim_frame);
    }
}

const donut_max_w = 200;
const donut_max_h = 80;
// Frame-local scratch for donut_mod.render (UI thread only): shade level per
// cell (0 = empty) and the z-buffer. Sized generously; larger panels clamp.
var donut_cell: [donut_max_w * donut_max_h]u8 = undefined;
var donut_depth: [donut_max_w * donut_max_h]f32 = undefined;

fn shadeColor(level: usize) u8 {
    // A dim-blue -> cyan -> white ramp, all basic ANSI (palette-safe).
    return if (level < 3) 4 else if (level < 6) 6 else if (level < 9) 14 else 15;
}

/// Compute one donut frame (via `donut_mod`) and blit it into the panel at
/// `(0, y0)` sized `w x h` (panel-relative columns/rows). The shade math lives in
/// `donut.zig`; here we only map levels to a glyph + colour and write cells.
fn drawDonut(win: vaxis.Window, y0: u16, w: u16, h: u16, frame: usize) void {
    const cw: usize = @min(@as(usize, w), donut_max_w);
    const ch: usize = @min(@as(usize, h), donut_max_h);
    if (cw < 8 or ch < 6) return;
    const cells = cw * ch;
    donut_mod.render(frame, cw, ch, donut_depth[0..cells], donut_cell[0..cells]);

    // ASCII shades map through the static table so the grapheme reference is
    // stable for vaxis (which stores it by reference until the flush).
    var yy: usize = 0;
    while (yy < ch) : (yy += 1) {
        var xx: usize = 0;
        while (xx < cw) : (xx += 1) {
            const level = donut_cell[yy * cw + xx];
            if (level == 0) continue;
            const col: u16 = @intCast(xx);
            const rr: u16 = y0 + @as(u16, @intCast(yy));
            if (rr >= win.height or col >= win.width) continue;
            win.writeCell(col, rr, .{
                .char = .{ .grapheme = ascii_table[donut_mod.shades[level - 1]][0..1], .width = 1 },
                .style = .{ .fg = .{ .index = shadeColor(level - 1) }, .bold = true },
            });
        }
    }
}

// vaxis skips repainting cells hidden behind a wide glyph (its skip-flag
// optimisation). When the Diff panel's content shrinks or changes, wide glyphs
// from a *previous* diff (emoji / CJK — e.g. bytes of binary content that happen
// to decode as UTF-8) can leave stray cells behind (see the "Cells Store
// Graphemes by Reference" gotcha). A one-shot full refresh whenever the diff
// content or scroll changes repaints every cell and clears them. Keyed on the
// slice identity + scroll so it fires only on change, never every frame (which
// would defeat vaxis' skip optimisation and the spinner/donut animations).
var last_diff_addr: usize = 0;
var last_diff_len: usize = 0;
var last_diff_scroll: usize = 0;
var last_diff_hscroll: u16 = 0;
var last_diff_spinner: bool = false;

// Word-level (intra-line) diff emphasis, cached per diff text so `worddiff.build`
// runs once per diff rather than every frame (scrolling a large diff stays cheap).
// Keyed on slice identity + length; a tiny ring covers the main preview and both
// staging panes at once. Freed at shutdown via `deinitWordCache`.
const WordCacheEntry = struct {
    addr: usize = 0,
    len: usize = 0,
    used: u64 = 0,
    gpa: ?std.mem.Allocator = null,
    lines: []worddiff.Emph = &.{},
};
var word_cache: [4]WordCacheEntry = .{ .{}, .{}, .{}, .{} };
var word_clock: u64 = 0;
var word_empty: [0]worddiff.Emph = .{};

/// Per-line word-emphasis for `text`, computed once and cached. Best-effort: an
/// allocation failure just yields no emphasis (diffs render as before).
fn wordEmphasis(gpa: std.mem.Allocator, text: []const u8) []worddiff.Emph {
    if (!word_diff_enabled or text.len == 0) return word_empty[0..];
    const addr = @intFromPtr(text.ptr);
    word_clock +%= 1;
    for (&word_cache) |*e| {
        if (e.gpa != null and e.addr == addr and e.len == text.len) {
            e.used = word_clock;
            return e.lines;
        }
    }
    var victim: *WordCacheEntry = &word_cache[0];
    for (&word_cache) |*e| {
        if (e.gpa == null) {
            victim = e;
            break;
        }
        if (e.used < victim.used) victim = e;
    }
    if (victim.gpa) |g| worddiff.free(g, victim.lines);
    const lines = worddiff.build(gpa, text) catch word_empty[0..];
    victim.* = .{ .addr = addr, .len = text.len, .used = word_clock, .gpa = gpa, .lines = lines };
    return lines;
}

fn emphFor(lines: []worddiff.Emph, idx: usize) worddiff.Emph {
    return if (idx < lines.len) lines[idx] else .{};
}

/// Release the word-emphasis cache (module-level, so it outlives the render loop
/// otherwise). Called from `run`'s teardown.
pub fn deinitWordCache() void {
    for (&word_cache) |*e| {
        if (e.gpa) |g| worddiff.free(g, e.lines);
        e.* = .{};
    }
}

fn refreshOnDiffChange(vx: *vaxis.Vaxis, app: *const app_mod.App) void {
    const addr = @intFromPtr(app.diff.ptr);
    const spinner = app.previewSpinnerVisible();
    if (addr == last_diff_addr and app.diff.len == last_diff_len and
        app.main_scroll == last_diff_scroll and app.main_hscroll == last_diff_hscroll and
        spinner == last_diff_spinner) return;
    last_diff_addr = addr;
    last_diff_len = app.diff.len;
    last_diff_scroll = app.main_scroll;
    last_diff_hscroll = app.main_hscroll;
    last_diff_spinner = spinner;
    vx.queueRefresh();
}

fn drawDiff(win: vaxis.Window, app: *const app_mod.App) void {
    if (app.staging_active) {
        return drawStagingPane(win, app, app.staging_diff, true, "No changes on this side - press [ or ] to switch", .main);
    }

    // Selection moved to something not yet loaded: show an animated spinner for
    // *this* item rather than the previous one's diff (which would be stale and
    // confusing). Each selection independently reflects its own load state.
    if (app.previewSpinnerVisible()) {
        const glyph = spinnerGlyph(app.spinner_frame);
        var buf: [48]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "{s} loading diff...", .{glyph}) catch "loading diff...";
        const mid_row: u16 = win.height / 2;
        const col: u16 = if (win.width > msg.len) (win.width - @as(u16, @intCast(msg.len))) / 2 else 0;
        // Same accent the push/pull/merge foreground-op spinner uses.
        print(win, mid_row, col, msg, styles().bottom_accent);
        return;
    }

    // Side-by-side layout, when the toggle is on and the preview is a diff wide
    // enough for two columns; otherwise the usual unified renderer below.
    if (app.splitActive()) {
        drawSideBySide(win, app);
        return;
    }

    // Preview text carries git's own ANSI colors (--color=always); `styles().normal`
    // is just the reset/base printAnsi falls back to.
    drawDiffContent(win, app, app.diff, .main);
}

/// Side-by-side Diff panel: the old file (left) and new file (right), aligned by
/// `app_mod.sideBySideRows`. Context lines appear on both sides, a change shows
/// its removed line left and added line right, and a `@@` header spans the full
/// width. Both columns pan together with `main_hscroll`.
fn drawSideBySide(win: vaxis.Window, app: *const app_mod.App) void {
    if (app.wrap_diff) return drawSideBySideWrapped(win, app);

    const st = styles();
    const sr = app.splitRows();
    const rows = sr.rows;
    const plain = sr.plain;
    // Word-level emphasis and the per-line index, both over the plain diff, so a
    // changed word gets the same highlight it does in the unified view.
    const emph_lines = wordEmphasis(app.allocator, plain);
    const offs = app_mod.lineOffsets(app.allocator, plain);

    const col_w = app.splitColWidth(win.width);
    if (col_w == 0) return;
    const digits = app.lineNoDigits();
    const g = app.splitGutter(); // number gutter width (digits + a space)
    const left_no_x: u16 = 1; // column 0 is the selection box's left edge
    const content_left_x: u16 = 1 + g;
    const sep_col = content_left_x + col_w + 1; // the middle of the three-cell gutter
    const right_no_x = content_left_x + col_w + 3;
    const right_x = right_no_x + g;
    const right_edge_x = win.width -| 1; // the selection box's right edge
    const h_off = app.main_hscroll;

    const left = win.child(.{ .x_off = content_left_x, .y_off = 0, .width = col_w, .height = win.height });
    const right = win.child(.{ .x_off = right_x, .y_off = 0, .width = col_w, .height = win.height });
    const box = app.selectedHunkRowBox();
    const text_sel = app.reviewSelRange();

    var screen_row: u16 = 0;
    var idx: usize = app.main_scroll;
    while (screen_row < win.height and idx < rows.len) : (idx += 1) {
        const r = rows[idx];
        const in_box = if (box) |b| (idx >= b.top and idx <= b.bottom) else false;
        if (r.kind == .spacer) {
            // The cursor hunk's spacer carries the box's bottom edge; the rest stay blank.
            if (box) |b| {
                if (idx == b.bottom + 1) drawHunkBoxBottom(win, screen_row, right_edge_x);
            }
            screen_row += 1;
            continue;
        }
        if (r.kind == .header) {
            if (in_box and idx == box.?.top) {
                drawHunkBoxTop(win, screen_row, r.left.text(plain), right_edge_x);
            } else {
                // A non-selected hunk header, inset past the box's margin column.
                print(win, screen_row, left_no_x, r.left.text(plain), st.hunk);
            }
            screen_row += 1;
            continue;
        }
        if (in_box) drawHunkBoxSides(win, screen_row, right_edge_x);
        drawLineNo(win, screen_row, left_no_x, digits, r.left.old_no);
        drawLineNo(win, screen_row, right_no_x, digits, r.right.new_no);
        print(win, screen_row, sep_col, box_vert, st.muted); // │ divider
        // The text selection highlights one column only; the other gets nothing.
        const row_cols = selColsFor(text_sel, idx);
        const sel_left: ?SelCols = if (text_sel) |s| (if (!s.right) row_cols else null) else null;
        const sel_right: ?SelCols = if (text_sel) |s| (if (s.right) row_cols else null) else null;
        drawSplitCell(left, screen_row, r.left, plain, offs, emph_lines, h_off, col_w, sel_left);
        drawSplitCell(right, screen_row, r.right, plain, offs, emph_lines, h_off, col_w, sel_right);
        screen_row += 1;
    }
    // Keep the selection box's top edge in view: pin its header to the top row
    // while scrolling through the hunk, drawn exactly like the box top.
    if (app.stickyHeaderRow()) |hrow| drawHunkBoxTop(win, 0, rows[hrow].left.text(plain), right_edge_x);
}

/// Draw a file line number right-aligned in the `digits`-wide gutter at column `x`,
/// in the muted style so it stays out of the way. Nothing is drawn for `0` (a cell
/// that has no number on this side, such as an added line in the old-file gutter).
fn drawLineNo(win: vaxis.Window, row: u16, x: u16, digits: u16, num: usize) void {
    if (num == 0) return;
    var buf: [16]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{num}) catch return;
    const pad: u16 = if (s.len < digits) digits - @as(u16, @intCast(s.len)) else 0;
    print(win, row, x + pad, s, styles().muted);
}

// Rounded box glyphs, matching the `single_rounded` border every panel uses, so
// the selected hunk reads as a nested panel rather than a foreign rectangle.
const box_vert = "\u{2502}"; // │
const box_horz = "\u{2500}"; // ─
const box_tl = "\u{256D}"; // ╭
const box_tr = "\u{256E}"; // ╮
const box_bl = "\u{2570}"; // ╰
const box_br = "\u{256F}"; // ╯

/// The top edge of the selection box: a rounded accent rule with the hunk's `@@`
/// header set into it as a title (`╭─ @@ ... ─────╮`), exactly the way the app
/// frames a focused panel. The whole frame uses the active-accent colour, so the
/// cursor hunk reads as a nested panel: clearly selected, and native to the UI.
fn drawHunkBoxTop(win: vaxis.Window, row: u16, title: []const u8, right_edge_x: u16) void {
    const accent = styles().active_border;
    print(win, row, 0, box_tl, accent);
    var x: u16 = 1;
    while (x < right_edge_x) : (x += 1) print(win, row, x, box_horz, accent);
    print(win, row, right_edge_x, box_tr, accent);
    // Set the header into the rule, a space on each side so the line does not run
    // into the text. Clipped to leave a `─` and the corner on the right.
    const start: u16 = 2;
    const limit = right_edge_x -| 1;
    if (start + 2 >= limit) return; // too narrow for " x "
    const after_lead = printSpan(win, row, start, " ", accent);
    const avail = (limit -| after_lead) -| 1; // keep a column for the trailing space
    const shown = if (title.len > avail) title[0..avail] else title;
    const after_title = printSpan(win, row, after_lead, shown, styles().active_title);
    _ = printSpan(win, row, after_title, " ", accent);
}

/// The left and right edges of the selection box on one of the hunk's body rows.
fn drawHunkBoxSides(win: vaxis.Window, row: u16, right_edge_x: u16) void {
    const accent = styles().active_border;
    print(win, row, 0, box_vert, accent);
    print(win, row, right_edge_x, box_vert, accent);
}

/// The bottom edge of the selection box: a rounded accent rule closing the frame
/// under the hunk's last row.
fn drawHunkBoxBottom(win: vaxis.Window, row: u16, right_edge_x: u16) void {
    const accent = styles().active_border;
    print(win, row, 0, box_bl, accent);
    var x: u16 = 1;
    while (x < right_edge_x) : (x += 1) print(win, row, x, box_horz, accent);
    print(win, row, right_edge_x, box_br, accent);
}

/// The diff line of the cursor hunk's `@@` header while the review is open, else
/// null. Used by the narrow-terminal unified fallback, which has no room for the
/// box and marks the selection by showing that header row in reverse video.
fn selectedHunkHeaderLine(app: *const app_mod.App) ?usize {
    if (app.mode != .diff_review) return null;
    const r = app.currentDiffHunkRange() orelse return null;
    return r.start;
}

/// `style` with reverse video turned on when `on`: the terminal swaps its own
/// fg/bg, so the result is always readable whatever the theme or terminal.
fn reverseIf(style: vaxis.Style, on: bool) vaxis.Style {
    if (!on) return style;
    var s = style;
    s.reverse = true;
    return s;
}

/// Draw one side-by-side cell (unwrapped) into its column window: the full diff
/// line (leading `+`/`-`/space marker included), clipped to `[h_off, h_off+width)`
/// and coloured by kind, with the changed words emphasized. A blank (padding)
/// cell draws nothing.
fn drawSplitCell(col: vaxis.Window, row: u16, cell: sidebyside.Cell, plain: []const u8, offs: []const usize, emph_lines: []worddiff.Emph, h_off: u16, width: u16, sel: ?SelCols) void {
    if (cell.kind == .blank) return;
    const line = if (cell.line < offs.len) blk: {
        const start = offs[cell.line];
        const end = std.mem.indexOfScalarPos(u8, plain, start, '\n') orelse plain.len;
        break :blk plain[start..end];
    } else cell.text(plain);
    const em = emphFor(emph_lines, cell.line);
    const sg = segSel(sel, h_off, h_off +| width);
    printAnsiEmph(col, row, line, splitStyle(cell.kind), sg.lo, sg.hi, h_off, em.spans, wordBg(em), width, false);
}

/// Soft-wrapped side-by-side: each column wraps to its width and a pair occupies
/// as many screen rows as its taller side (`app_mod.sideBySideWrapRows`).
fn drawSideBySideWrapped(win: vaxis.Window, app: *const app_mod.App) void {
    const st = styles();
    const sr = app.splitRows();
    const plain = sr.plain;
    const emph_lines = wordEmphasis(app.allocator, plain);
    const vrows = app.splitWrapRows();

    const col_w = app.splitColWidth(win.width);
    if (col_w == 0) return;
    const digits = app.lineNoDigits();
    const g = app.splitGutter();
    const left_no_x: u16 = 1;
    const content_left_x: u16 = 1 + g;
    const sep_col = content_left_x + col_w + 1;
    const right_no_x = content_left_x + col_w + 3;
    const right_x = right_no_x + g;
    const right_edge_x = win.width -| 1;

    const left = win.child(.{ .x_off = content_left_x, .y_off = 0, .width = col_w, .height = win.height });
    const right = win.child(.{ .x_off = right_x, .y_off = 0, .width = col_w, .height = win.height });
    const box = app.selectedHunkRowBox();

    var screen_row: u16 = 0;
    var idx: usize = app.main_scroll;
    while (screen_row < win.height and idx < vrows.len) : (idx += 1) {
        const v = vrows[idx];
        const in_box = if (box) |b| (idx >= b.top and idx <= b.bottom) else false;
        if (v.spacer) {
            if (box) |b| {
                if (idx == b.bottom + 1) drawHunkBoxBottom(win, screen_row, right_edge_x);
            }
            screen_row += 1;
            continue;
        }
        if (v.header) {
            if (in_box and idx == box.?.top) {
                drawHunkBoxTop(win, screen_row, plain[v.hoff .. v.hoff + v.hlen], right_edge_x);
            } else {
                print(win, screen_row, left_no_x, plain[v.hoff .. v.hoff + v.hlen], st.hunk);
            }
            screen_row += 1;
            continue;
        }
        if (in_box) drawHunkBoxSides(win, screen_row, right_edge_x);
        drawLineNo(win, screen_row, left_no_x, digits, v.left.old_no);
        drawLineNo(win, screen_row, right_no_x, digits, v.right.new_no);
        print(win, screen_row, sep_col, box_vert, st.muted);
        drawSplitSeg(left, screen_row, v.left, plain, emph_lines);
        drawSplitSeg(right, screen_row, v.right, plain, emph_lines);
        screen_row += 1;
    }
    if (app.stickyHeaderRow()) |hrow| {
        const vh = vrows[hrow];
        drawHunkBoxTop(win, 0, plain[vh.hoff .. vh.hoff + vh.hlen], right_edge_x);
    }
}

/// Draw one wrapped segment into its column: the segment's visual window of its
/// full diff line, coloured by kind with word emphasis carried across the wrap.
fn drawSplitSeg(col: vaxis.Window, row: u16, seg: app_mod.SplitSeg, plain: []const u8, emph_lines: []worddiff.Emph) void {
    if (!seg.present) return;
    const line = plain[seg.off .. seg.off + seg.len];
    const em = emphFor(emph_lines, seg.line);
    printAnsiEmph(col, row, line, splitStyle(seg.kind), 0, 0, seg.vis_start, em.spans, wordBg(em), seg.vis_end - seg.vis_start, false);
}

fn splitStyle(kind: sidebyside.CellKind) vaxis.Style {
    const st = styles();
    return switch (kind) {
        .add => st.added,
        .del => st.removed,
        else => st.normal,
    };
}

/// The mouse text-selection's visual-column range on source `line`, or null when
/// the line is outside the selection. `end` is unbounded (maxInt) for lines
/// before the last, so a whole wrapped line stays selected across its rows.
const SelCols = struct { start: usize, end: usize };
fn selColsFor(sel: anytype, line: usize) ?SelCols {
    const s = sel orelse return null;
    if (line < s.sl or line > s.el) return null;
    return .{
        .start = if (line == s.sl) s.sc else 0,
        .end = if (line == s.el) s.ec else std.math.maxInt(usize),
    };
}

/// Intersect a selection column range with a segment's visual window
/// `[vis_start, vis_end)`, returning the on-screen `[lo, hi)` (relative to the
/// segment start). Empty (0,0) when nothing on this segment is selected.
fn segSel(cols: ?SelCols, vis_start: u16, vis_end: u16) struct { lo: u16, hi: u16 } {
    const c = cols orelse return .{ .lo = 0, .hi = 0 };
    const lo = @max(c.start, @as(usize, vis_start));
    const hi = @min(c.end, @as(usize, vis_end));
    if (lo >= hi) return .{ .lo = 0, .hi = 0 };
    return .{ .lo = @intCast(lo - vis_start), .hi = @intCast(hi - vis_start) };
}

fn wordBg(em: worddiff.Emph) u8 {
    return if (em.added) ui_theme.word_add_bg else ui_theme.word_del_bg;
}

/// The main-preview diff renderer, in both truncate and soft-wrap modes. Git
/// colors each line itself (`--color=always`), so the base is always the reset.
/// In wrap mode one source line spans several rows via `diffwrap`; in truncate
/// mode it is one row shifted by `main_hscroll`. Word emphasis and mouse
/// selection are mapped onto each rendered segment.
fn drawDiffContent(win: vaxis.Window, app: *const app_mod.App, text: []const u8, pane: app_mod.SelPane) void {
    const base = styles().normal;
    const emph_lines = wordEmphasis(app.allocator, text);
    const sel = app.diffSelectionRangeFor(pane);

    // Hunk cursor (the narrow-terminal fallback for the review): show the selected
    // hunk's `@@` header line in reverse video, matching the side-by-side view.
    const sel_header = if (pane == .main) selectedHunkHeaderLine(app) else null;
    const baseFor = struct {
        fn f(b: vaxis.Style, header: ?usize, line: usize) vaxis.Style {
            return reverseIf(b, header != null and line == header.?);
        }
    }.f;

    if (app.wrap_diff) {
        const rows = app_mod.wrapRowsFor(app.allocator, text, win.width);
        var screen_row: u16 = 0;
        while (screen_row < win.height) : (screen_row += 1) {
            const vidx = app.main_scroll + screen_row;
            if (vidx >= rows.len) break;
            const wr = rows[vidx];
            const line = text[wr.start..wr.end];
            const lb = baseFor(base, sel_header, wr.line);
            const em = emphFor(emph_lines, wr.line);
            const sg = segSel(selColsFor(sel, wr.line), wr.vis_start, wr.vis_end);
            printAnsiEmph(win, screen_row, line, lb, sg.lo, sg.hi, wr.vis_start, em.spans, wordBg(em), wr.vis_end - wr.vis_start, false);
        }
        return;
    }

    const h_off = app.main_hscroll;
    // Jump straight to the first visible line via the cached line-offset index
    // (O(height)); only fall back to a from-the-top split when the index could
    // not be built. The old unconditional split skipped `main_scroll` lines each
    // frame, which is O(scroll) and made scrolling a long diff clunky.
    const offs = app_mod.lineOffsets(app.allocator, text);
    if (offs.len > 0) {
        var row: u16 = 0;
        while (row < win.height) : (row += 1) {
            const abs_line = app.main_scroll + row;
            if (abs_line >= offs.len) break;
            const start = offs[abs_line];
            const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
            const line = text[start..end];
            const lb = baseFor(base, sel_header, abs_line);
            const em = emphFor(emph_lines, abs_line);
            const sg = segSel(selColsFor(sel, abs_line), h_off, h_off +| win.width);
            printAnsiEmph(win, row, line, lb, sg.lo, sg.hi, h_off, em.spans, wordBg(em), std.math.maxInt(u16), false);
        }
        return;
    }
    var lines = std.mem.splitScalar(u8, text, '\n');
    var skipped: usize = 0;
    while (skipped < app.main_scroll) : (skipped += 1) {
        if (lines.next() == null) return;
    }
    var row: u16 = 0;
    while (row < win.height) : (row += 1) {
        const line = lines.next() orelse break;
        const abs_line = app.main_scroll + row;
        const lb = baseFor(base, sel_header, abs_line);
        const em = emphFor(emph_lines, abs_line);
        const sg = segSel(selColsFor(sel, abs_line), h_off, h_off +| win.width);
        printAnsiEmph(win, row, line, lb, sg.lo, sg.hi, h_off, em.spans, wordBg(em), std.math.maxInt(u16), false);
    }
}

/// Render one side of the staging diff. The plain (--no-color) text is colorized
/// per line; the `active` pane shows the line/range highlight and scrolls with
/// `main_scroll`, while an inactive pane (the read-only side in split view)
/// renders from the top with no highlight.
fn drawStagingPane(win: vaxis.Window, app: *const app_mod.App, text: []const u8, active: bool, empty_msg: []const u8, pane: app_mod.SelPane) void {
    if (text.len == 0) {
        print(win, 0, 0, empty_msg, styles().muted);
        return;
    }
    var hl_start: usize = 0;
    var hl_end: usize = 0;
    if (active) {
        const anchor = app.staging_anchor orelse app.staging_cursor;
        hl_start = @min(anchor, app.staging_cursor);
        hl_end = @max(anchor, app.staging_cursor) + 1;
    }
    const scroll: usize = if (active) app.main_scroll else 0;
    // Only the active pane scrolls horizontally; the read-only side stays at the
    // left so both halves of a split stay legible.
    const h_off: u16 = if (active and !app.wrap_diff) app.main_hscroll else 0;
    const sel = app.diffSelectionRangeFor(pane);
    const emph_lines = wordEmphasis(app.allocator, text);

    // The plain (--no-color) line's base style: diff colour plus the patch-builder
    // and line-cursor highlight backgrounds, which span all of a wrapped line.
    const baseOf = struct {
        fn f(a: *const app_mod.App, line: []const u8, abs_line: usize, act: bool, hs: usize, he: usize) vaxis.Style {
            var style = diffStyle(line);
            if (a.staging_patch_mode and abs_line < a.patch_work_included.len and
                a.patch_work_included[abs_line] and line.len > 0 and (line[0] == '+' or line[0] == '-'))
            {
                style.bg = .{ .index = 22 };
            }
            if (act and abs_line >= hs and abs_line < he) style.bg = .{ .index = 8 };
            return style;
        }
    }.f;

    if (app.wrap_diff) {
        const rows = app_mod.wrapRowsFor(app.allocator, text, win.width);
        var screen_row: u16 = 0;
        while (screen_row < win.height) : (screen_row += 1) {
            const vidx = scroll + screen_row;
            if (vidx >= rows.len) break;
            const wr = rows[vidx];
            const line = text[wr.start..wr.end];
            const base = baseOf(app, line, wr.line, active, hl_start, hl_end);
            if (std.meta.activeTag(base.bg) != .default) fillRow(win, screen_row, base);
            const em = emphFor(emph_lines, wr.line);
            const sg = segSel(selColsFor(sel, wr.line), wr.vis_start, wr.vis_end);
            printAnsiEmph(win, screen_row, line, base, sg.lo, sg.hi, wr.vis_start, em.spans, wordBg(em), wr.vis_end - wr.vis_start, false);
        }
        return;
    }

    // Jump to the first visible line via the cached line index (O(height))
    // rather than re-splitting the whole diff from the top every frame.
    const offs = app_mod.lineOffsets(app.allocator, text);
    if (offs.len > 0) {
        var row: u16 = 0;
        while (row < win.height) : (row += 1) {
            const abs_line = scroll + row;
            if (abs_line >= offs.len) break;
            const start = offs[abs_line];
            const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
            const line = text[start..end];
            const base = baseOf(app, line, abs_line, active, hl_start, hl_end);
            if (std.meta.activeTag(base.bg) != .default) fillRow(win, row, base);
            const em = emphFor(emph_lines, abs_line);
            const sg = segSel(selColsFor(sel, abs_line), h_off, h_off +| win.width);
            printAnsiEmph(win, row, line, base, sg.lo, sg.hi, h_off, em.spans, wordBg(em), std.math.maxInt(u16), false);
        }
        return;
    }
    var lines = std.mem.splitScalar(u8, text, '\n');
    var skipped: usize = 0;
    while (skipped < scroll) : (skipped += 1) {
        if (lines.next() == null) return;
    }
    var row: u16 = 0;
    while (row < win.height) : (row += 1) {
        const line = lines.next() orelse break;
        const abs_line = scroll + row;
        const base = baseOf(app, line, abs_line, active, hl_start, hl_end);
        if (std.meta.activeTag(base.bg) != .default) fillRow(win, row, base);
        const em = emphFor(emph_lines, abs_line);
        const sg = segSel(selColsFor(sel, abs_line), h_off, h_off +| win.width);
        printAnsiEmph(win, row, line, base, sg.lo, sg.hi, h_off, em.spans, wordBg(em), std.math.maxInt(u16), false);
    }
}

/// Split staging view: Unstaged on the left, Staged on the right, with the
/// active side bordered as focused. The active side is `app.staging_diff`; the
/// other is the read-only `app.staging_other_diff`.
fn drawStagingSplit(root: vaxis.Window, app: *app_mod.App, x: u16, y: u16, w: u16, h: u16) void {
    const left_w = w / 2;
    const unstaged_active = !app.staging_staged_view;
    const unstaged_text = if (unstaged_active) app.staging_diff else app.staging_other_diff;
    const staged_text = if (unstaged_active) app.staging_other_diff else app.staging_diff;
    const focused = app.focus == .main;
    // The active pane scrolls with main_scroll; the read-only one shows the top.
    const unstaged_pos: usize = if (unstaged_active) app.main_scroll else 0;
    const staged_pos: usize = if (unstaged_active) 0 else app.main_scroll;
    // Scrollbar length is visual rows when wrapping, source lines otherwise.
    const rowsOf = struct {
        fn f(a: *app_mod.App, text: []const u8, panel_w: u16) usize {
            // Cached line index / wrap rows, not a fresh per-frame scan.
            if (!a.wrap_diff) return app_mod.lineOffsets(a.allocator, text).len;
            return app_mod.wrapRowsFor(a.allocator, text, panel_w -| 2).len;
        }
    }.f;
    const left = panel(root, x, y, left_w, h, titleWithWrap(app, "Unstaged", &main_title_wrap_buf), focused and unstaged_active, .{ .len = rowsOf(app, unstaged_text, left_w), .pos = unstaged_pos });
    const right = panel(root, x + left_w, y, w - left_w, h, titleWithWrap(app, "Staged", &split_title_buf), focused and !unstaged_active, .{ .len = rowsOf(app, staged_text, w - left_w), .pos = staged_pos });
    app.main_view_height = if (unstaged_active) left.height else right.height;
    app.main_view_width = if (unstaged_active) left.width else right.width;
    // The active side (`staging_diff`) is the `.main` selection pane; the
    // read-only side is `.other` — matching `App.paneRectFor`.
    const left_pane: app_mod.SelPane = if (unstaged_active) .main else .other;
    const right_pane: app_mod.SelPane = if (unstaged_active) .other else .main;
    drawStagingPane(left, app, unstaged_text, unstaged_active, "No unstaged changes", left_pane);
    drawStagingPane(right, app, staged_text, !unstaged_active, "No staged changes", right_pane);
}

fn drawBottom(win: vaxis.Window, app: *app_mod.App) void {
    const st = styles();
    var fill_row: u16 = 0;
    while (fill_row < win.height) : (fill_row += 1) fillRow(win, fill_row, st.bottom);
    // No selectable message unless the normal-mode branch below draws one.
    app.footer_msg_len = 0;
    // The commit-graph viewer and the recent-repositories switcher are full
    // overlays with their own footers, so the panel hints below them are just
    // noise — keep the main bar clean while they're open (the normal footer
    // returns automatically once they close).
    if (app.mode == .commit_graph or app.mode == .recent_repos or app.mode == .pr_preview) return;
    if (app.mode == .commit_prompt) {
        print(win, 0, 0, "tab switch field  -  enter commit/newline  -  esc cancel", st.bottom_accent);
        return;
    }
    if (app.mode == .file_filter_prompt) {
        print(win, 0, 0, "filter: ", st.bottom_accent);
        // The field starts at column 8; scroll within the remaining width.
        const field_w: usize = if (win.width > 8) win.width - 8 else 0;
        const caret = @min(app.file_filter_cursor, app.file_filter_buffer.items.len);
        const sc = fieldScroll(app.file_filter_buffer.items, caret, field_w, app.file_filter_scroll);
        app.file_filter_scroll = sc.col_origin;
        print(win, 0, 8, app.file_filter_buffer.items[sc.origin..], st.bottom);
        win.showCursor(8 + sc.view, 0);
        return;
    }
    if (app.mode == .branch_filter_prompt) {
        print(win, 0, 0, "filter: ", st.bottom_accent);
        const field_w: usize = if (win.width > 8) win.width - 8 else 0;
        const caret = @min(app.branch_filter_cursor, app.branch_filter_buffer.items.len);
        const sc = fieldScroll(app.branch_filter_buffer.items, caret, field_w, app.branch_filter_scroll);
        app.branch_filter_scroll = sc.col_origin;
        print(win, 0, 8, app.branch_filter_buffer.items[sc.origin..], st.bottom);
        win.showCursor(8 + sc.view, 0);
        return;
    }
    if (app.mode == .status_filter_menu) {
        print(win, 0, 0, "status filter  -  j/k move  enter apply  esc cancel", st.bottom_accent);
        return;
    }
    if (app.mode == .menu) {
        print(win, 0, 0, "j/k move  -  enter select  -  esc cancel", st.bottom_accent);
        return;
    }
    if (app.mode == .text_prompt) {
        print(win, 0, 0, "enter confirm  -  esc cancel", st.bottom_accent);
        return;
    }
    if (app.mode == .credential_prompt) {
        print(win, 0, 0, "credentials  -  enter next/confirm  -  esc cancel", st.bottom_accent);
        return;
    }
    if (app.mode == .confirmation) {
        print(win, 0, 0, "y/enter confirm  -  n/esc cancel", st.bottom_accent);
        return;
    }
    if (app.mode == .command_log) {
        print(win, 0, 0, "command log  -  press any key to close", st.bottom_accent);
        return;
    }
    if (app.mode == .help) {
        print(win, 0, 0, "help  -  j/k scroll  -  any other key closes", st.bottom_accent);
        return;
    }

    var col: u16 = 0;
    if (app.message.len > 0) {
        // Register the message as a mouse-selectable span (see handleMouse). Its
        // origin is this bar's absolute top-left; offsets are byte == column.
        app.footer_msg_x = @intCast(@max(win.x_off, 0));
        app.footer_msg_y = @intCast(@max(win.y_off, 0));
        app.footer_msg_len = app.message.len;
        col = printSpan(win, 0, 0, app.message, st.bottom);
        // Highlight the dragged selection over the base text.
        if (app.footer_sel_active and app.footer_sel_dragged) {
            const lo = @min(app.footer_sel_anchor, app.footer_sel_head);
            const hi = @min(@max(app.footer_sel_anchor, app.footer_sel_head), app.message.len);
            if (hi > lo) {
                var sel_style = st.bottom;
                sel_style.bg = .{ .index = ui_theme.selected_bg };
                _ = printSpan(win, 0, @intCast(lo), app.message[lo..hi], sel_style);
            }
        }
        col = printSpan(win, 0, col, "  |  ", st.bottom);
    }
    // Screen-mode badge, right-aligned so the current mode is visible even in
    // full mode, where only the focused panel and this bar remain on screen. The
    // hints draw into a window narrowed to leave room, so they never collide.
    // (The diff-context state is shown in the Diff panel title instead, next to
    // the wrap indicator.)
    const mode_label: []const u8 = if (!app.screenModeActive()) "" else switch (app.screen_mode) {
        .normal => "",
        .half => "[half]",
        .full => "[full]",
    };
    if (mode_label.len > 0 and win.width > mode_label.len + 1) {
        const bw: u16 = @intCast(mode_label.len + 1); // +1 leading gap
        drawHints(win.child(.{ .x_off = 0, .y_off = 0, .width = win.width - bw, .height = win.height }), 0, col, contextHints(app), st.hint_key, st.hint_desc);
        var badge = st.bottom;
        badge.fg = st.bottom_accent.fg;
        badge.bold = true;
        _ = printSpan(win, 0, win.width - @as(u16, @intCast(mode_label.len)), mode_label, badge);
    } else {
        drawHints(win, 0, col, contextHints(app), st.hint_key, st.hint_desc);
    }
}

/// Render keybinding hints: each "<key> <description>" group (groups separated
/// by two spaces) draws the leading key token highlighted and the rest in the
/// footer colour. Groups that overflow the width wrap onto the next row (flush
/// left), never split mid-group, up to `win.height` rows; the rest truncates
/// (still reachable via `?`). See `hintRowsNeeded` for the matching measurement.
fn drawHints(win: vaxis.Window, start_row: u16, start_col: u16, hints: []const u8, key_st: vaxis.Style, desc_st: vaxis.Style) void {
    var row = start_row;
    var col = start_col;
    var first_on_row = true; // no leading separator for the first group of a row
    var it = std.mem.splitSequence(u8, hints, "  ");
    while (it.next()) |raw| {
        const group = std.mem.trim(u8, raw, " ");
        if (group.len == 0) continue;
        const gw: u16 = @intCast(group.len);
        const sep: u16 = if (first_on_row) 0 else 2;
        // Wrap when this group would overflow — but only if the row already has
        // content (col != 0), so an over-wide group on an empty row still prints
        // (clipped) rather than looping. A leading status message leaves col > 0,
        // so the first hint group can wrap under it instead of being clipped.
        if (col != 0 and col + sep + gw > win.width) {
            row += 1;
            if (row >= win.height) return; // out of footer rows: truncate
            col = 0;
            first_on_row = true;
        }
        if (!first_on_row) col = printSpan(win, row, col, "  ", desc_st);
        first_on_row = false;
        if (std.mem.indexOfScalar(u8, group, ' ')) |sp| {
            col = printSpan(win, row, col, group[0..sp], key_st); // key token
            col = printSpan(win, row, col, group[sp..], desc_st); // " description"
        } else {
            col = printSpan(win, row, col, group, key_st); // key-only group
        }
    }
}

/// The number of rows the hints wrap onto at `width`, starting at `start_col` on
/// the first row and column 0 on later rows. Mirrors `drawHints`' wrapping so the
/// footer can reserve exactly the height it will draw. Always at least 1.
fn hintRowsNeeded(width: u16, start_col: u16, hints: []const u8) u16 {
    var row: u16 = 0;
    var col = start_col;
    var first_on_row = true;
    var it = std.mem.splitSequence(u8, hints, "  ");
    while (it.next()) |raw| {
        const group = std.mem.trim(u8, raw, " ");
        if (group.len == 0) continue;
        const gw: u16 = @intCast(group.len);
        const sep: u16 = if (first_on_row) 0 else 2;
        if (col != 0 and col + sep + gw > width) {
            row += 1;
            col = 0;
            first_on_row = true;
        }
        col += (if (first_on_row) @as(u16, 0) else 2) + gw;
        first_on_row = false;
    }
    return row + 1;
}

/// Every footer context whose hints can wrap. The bar reserves a height that
/// fits the busiest of these (see `stableFooterRows`), so the footer stays put
/// as you move between panels or a status message comes and goes — only the
/// terminal *width* changes its height. Not every field permutation matters;
/// this is the set of stages `footerHints` produces distinct strings for.
const footer_contexts = [_]FooterCtx{
    .{ .focus = .status },
    .{ .focus = .files, .files_tab = .files },
    .{ .focus = .files, .files_tab = .worktrees },
    .{ .focus = .files, .files_tab = .submodules },
    .{ .focus = .files, .conflict = true },
    .{ .focus = .branches, .branches_tab = .local },
    .{ .focus = .branches, .branches_tab = .remotes },
    .{ .focus = .branches, .branches_tab = .remotes, .remote_drill = true },
    .{ .focus = .branches, .branches_tab = .tags },
    .{ .focus = .branches, .branch_commits = true },
    .{ .focus = .branches, .branch_commits = true, .branch_files = true },
    .{ .focus = .commits },
    .{ .focus = .commits, .reflog = true },
    .{ .focus = .commits, .divergence = true },
    .{ .focus = .commits, .commits_files = true },
    .{ .focus = .stash },
    .{ .focus = .main },
    .{ .focus = .main, .main_file = true },
    .{ .focus = .main, .fullscreen = true },
    .{ .focus = .main, .fullscreen = true, .main_file = true },
    .{ .staging = true },
    .{ .staging_patch = true },
    .{ .rebase_plan = true },
};

/// The footer's reserved height: enough rows for the busiest panel's hints at
/// `width`, capped by `footer_hint_rows`. `start_col` is where the hints begin on
/// the first row — past any status message and its separator — and MUST match what
/// `drawHints` uses, otherwise the draw can need a row the reserve did not leave
/// (a wider window then shows fewer hints than a narrower one). Independent of the
/// focused panel, so navigating never reflows the body; only the width and the
/// message length move it. `off`/one-row caps yield 1.
fn stableFooterRows(width: u16, cap: u16, start_col: u16) u16 {
    if (cap <= 1) return 1;
    var rows: u16 = 1;
    for (footer_contexts) |ctx| {
        rows = @max(rows, hintRowsNeeded(width, start_col, footerHints(ctx)));
    }
    return @min(rows, cap);
}

/// How many rows the bottom bar reserves for `app`. Disabled (`footer_hint_rows
/// = 0`) drops the bar entirely during navigation and hands the row back to the
/// panels, keeping one row only for modes that render an interactive prompt into
/// it. Otherwise the height is stable, per `stableFooterRows`.
fn footerHeight(app: *const app_mod.App, width: u16) u16 {
    return footerRowsFor(app.config.footer_hint_rows, app.mode, width, footerHintStartCol(app));
}

/// The column the hints start on in the footer's first row: past the selectable
/// status message and its "  |  " separator, or 0 when there is no message. Feeds
/// both the height reserve and the draw so they agree. Byte length is used as the
/// column width, matching `drawBottom`, which treats the message as ASCII columns.
fn footerHintStartCol(app: *const app_mod.App) u16 {
    if (app.message.len == 0) return 0;
    return @intCast(@min(app.message.len + 5, @as(usize, std.math.maxInt(u16)))); // 5 = "  |  "
}

/// Pure core of `footerHeight` (no `App`, so it is unit-testable).
fn footerRowsFor(wrap: model.FooterHintWrap, mode: app_mod.Mode, width: u16, start_col: u16) u16 {
    switch (wrap) {
        .off => return if (footerHasModalPrompt(mode)) 1 else 0,
        else => {},
    }
    return stableFooterRows(width, wrap.cap(), start_col);
}

/// Modes that render an interactive prompt (or an overlay's footer line) into the
/// bottom bar, so it must keep a row even when the hint footer is disabled. The
/// complement — normal navigation and the in-progress operation views — is what a
/// disabled footer reclaims.
fn footerHasModalPrompt(mode: app_mod.Mode) bool {
    return switch (mode) {
        .normal, .operation, .rebase_plan, .conflict_resolve => false,
        else => true,
    };
}

/// The view state that selects a footer hint line. A small value type so the
/// footer copy can be unit-tested without constructing a whole `App`.
const FooterCtx = struct {
    focus: model.Focus = .status,
    branches_tab: app_mod.BranchesTab = .local,
    files_tab: app_mod.FilesTab = .files,
    /// Remotes tab: drilled into a remote's branches (vs the remotes list).
    remote_drill: bool = false,
    /// Building a patch line-by-line (the per-line selection view).
    staging_patch: bool = false,
    /// The hunk/line staging view is open.
    staging: bool = false,
    /// Commits panel drilled into a commit's file list.
    commits_files: bool = false,
    /// Commits panel showing the Reflog tab (vs the commit log).
    reflog: bool = false,
    /// Commits panel showing the Divergence tab (ahead/behind vs upstream).
    divergence: bool = false,
    /// The interactive-rebase plan editor is open.
    rebase_plan: bool = false,
    /// Branches panel drilled into a branch's commit list.
    branch_commits: bool = false,
    /// Within the Branches drill, showing a commit's file list (vs the commits).
    branch_files: bool = false,
    /// A merge/rebase/conflict is in progress (data.state != .clean).
    conflict: bool = false,
    /// The Diff panel is showing a working-tree file (so `e` can edit it).
    main_file: bool = false,
    /// The Diff/main panel is maximised to full screen.
    fullscreen: bool = false,
    /// Commits are on the cherry-pick clipboard, so `V` can paste them. Shown as
    /// a `V paste` hint on the Local branches tab (paste onto the current branch).
    commits_copied: bool = false,
};

/// Keybinding hints for the current stage. A global suffix is appended since
/// those keys apply everywhere — except in the Branches list, where `R` renames
/// rather than refreshes, so that footer uses a suffix without "R refresh".
fn footerHints(c: FooterCtx) []const u8 {
    const global = "  +/_ size  @ log  ? help  ^z undo  R refresh  q quit";
    const global_branches = "  +/_ size  @ log  ? help  ^z undo  q quit";
    // The main panel is the `z` fullscreen special case; `+`/`_` are inert
    // there, so its footer drops the `+/_ size` hint.
    const global_main = "  @ log  ? help  ^z undo  R refresh  q quit";
    // Local branches tab, split so the optional `V paste` hint (shown only when
    // commits are copied) can be inserted before the tab switcher.
    const local_branch_hints = "space checkout  c by-name  n new  R rename  d delete  M merge  r rebase  g reset  f ff  F force-co  T tag  N move  G pr  y copy  s sort  w worktree  W diff";
    const local_branch_tail = "  [/] tabs" ++ global_branches;
    if (c.rebase_plan) {
        return "j/k move  p pick  d drop  s squash  f fixup  e edit  ^j/^k reorder  enter run  esc cancel";
    }
    if (c.staging_patch) {
        return "j/k line  v range  space add/remove line (@@=hunk)  ^p patch  e edit  esc back" ++ global;
    }
    if (c.staging) {
        return "j/k line  J/K hunk  v range  space stage/unstage  d discard (@@=hunk)  [/] staged/unstaged  \\ split  | side-by-side  c/A commit/amend  e edit  esc back" ++ global;
    }
    // A commit's file list, building a custom patch: `space` toggles the whole
    // file, `enter` opens per-line selection, `^p` opens the patch menu, `e`
    // edits the file. Shared by the Commits and Branches sub-commits drills.
    const commit_files_hint = "j/k file  space toggle file  enter pick lines  ^p patch  e edit  esc back";
    if (c.commits_files and c.focus == .commits) {
        return commit_files_hint ++ global;
    }
    // Branches-panel sub-commits drill: commit list, or the selected commit's
    // file list — branch-management keys don't apply here.
    if (c.branch_commits and c.focus == .branches) {
        return if (c.branch_files)
            commit_files_hint ++ global
        else
            "j/k commit  enter files  c/V/C copy/paste/clear commit  y copy hash  esc back" ++ global;
    }
    if (c.conflict and c.focus == .files) {
        // No "esc back" here: the Files panel is at the top level during a
        // conflict, so esc has nothing to back out to (only `q` quits). `enter`
        // opens the per-conflict resolver directly; `space` opens the menu with
        // every route (one by one, take ours/theirs, edit, mark resolved).
        return "enter resolve one by one  space resolve menu  m continue/abort  d discard" ++ global;
    }
    if (c.focus == .branches) {
        return switch (c.branches_tab) {
            // `V paste` appears only when commits are copied (from the Commits
            // panel): it cherry-picks them onto the current branch.
            .local => if (c.commits_copied)
                local_branch_hints ++ "  V paste" ++ local_branch_tail
            else
                local_branch_hints ++ local_branch_tail,
            .remotes => if (c.remote_drill)
                "space checkout  n new-local  M merge  r rebase  g reset  u upstream  d delete  y copy  w worktree  W diff  enter commits  esc back" ++ global_branches
            else
                "enter/space branches  n add  e edit  d remove  f fetch  [/] tabs" ++ global_branches,
            .tags => "space checkout  n new-tag  d delete  P push  g reset  y copy  w worktree  W diff  [/] tabs" ++ global_branches,
        };
    }
    if (c.focus == .files) {
        return switch (c.files_tab) {
            .files => "space stage  a all  c/w commit/no-verify  A amend  e edit  d discard  i ignore/exclude  y copy  ^f fixup-base  s stash  / filter  ` tree  enter hunks  [/] tabs" ++ global,
            .worktrees => "space/enter switch  n new  o editor  d remove  [/] tabs" ++ global,
            .submodules => "enter enter  space update  n add  e edit-url  d remove  b bulk  [/] tabs" ++ global,
        };
    }
    return switch (c.focus) {
        .status => "1-5 panels  enter inspect  u check for updates  f fetch  p pull  P push" ++ global,
        .files => unreachable,
        .branches => unreachable,
        .commits => if (c.divergence)
            "\u{2191} ahead / \u{2193} incoming  space checkout  n new-branch  c/V/C copy/paste/clear commit  y copy menu  W diff  [/] tabs" ++ global
        else if (c.reflog)
            "space checkout  g reset  n new-branch  c/V/C copy/paste/clear commit  y copy menu  o browser  W diff  [/] tabs" ++ global
        else
            "enter files  space checkout  n/N branch/move  T tag  g reset  t revert  x verify-sig  c/V/C copy/paste/clear commit  y copy menu  d/s/f/e/r rebase  F fixup  S autosquash  B mark-base  G pr  ^l graph  W diff  / filter  b bisect  ^j/^k move" ++ global,
        .stash => "space apply  g pop  d drop  r rename  w patch  y copy  enter view" ++ global,
        .main => if (c.fullscreen)
            (if (c.main_file)
                "enter stage  j/k scroll  H/L pan  ^w wrap  | side-by-side  e edit  PgUp/PgDn page  drag select  y copy all  z exit full  esc back" ++ global_main
            else
                "j/k scroll  H/L pan  ^w wrap  | side-by-side  PgUp/PgDn page  drag select  y copy all  z exit full  esc back" ++ global_main)
        else if (c.main_file)
            "enter stage  j/k scroll  H/L pan  ^w wrap  | side-by-side  e edit  PgUp/PgDn page  drag select  y copy all  z full  esc back" ++ global_main
        else
            "j/k scroll  H/L pan  ^w wrap  | side-by-side  PgUp/PgDn page  drag select  y copy all  z full  esc back" ++ global_main,
    };
}

/// Footer hints for the live app — projects `App` state onto `FooterCtx`.
fn contextHints(app: *const app_mod.App) []const u8 {
    return footerHints(.{
        .focus = app.focus,
        .branches_tab = app.branches_tab,
        .files_tab = app.files_tab,
        .remote_drill = app.remoteDrillActive(),
        .staging_patch = app.staging_patch_mode,
        .staging = app.staging_active,
        .commits_files = app.commitsFilesActive(),
        .reflog = app.commits_tab == .reflog,
        .divergence = app.commits_tab == .divergence,
        .rebase_plan = app.mode == .rebase_plan,
        .branch_commits = app.branch_commits_active,
        .branch_files = app.branchFilesActive(),
        .conflict = app.data.state != .clean,
        // `e` edits the file when the Diff panel shows a working-tree file.
        .main_file = app.focus == .main and !app.staging_active and
            app.contentFocus() == .files and app.selectedFile() != null,
        .fullscreen = app.mainFullscreen(),
        .commits_copied = app.copied_commits.items.len > 0,
    });
}

/// How a row's selection is drawn: not selected, selected in an unfocused panel
/// (dim highlight so it stays visible), or selected in the
/// focused panel (full highlight).
const Sel = enum { none, inactive, active };

/// The selection state for a row given whether it's the selected index and
/// whether its panel has focus.
fn selOf(selected: bool, focused: bool) Sel {
    if (!selected) return .none;
    return if (focused) .active else .inactive;
}

/// Selection style for a list row that may be inside a multi-range: the cursor
/// row keeps the full highlight; other in-range rows get the dimmer one.
/// `ord` is the row's index in the panel's range space (= its cursor index).
fn rowSel(app: *const app_mod.App, render_focus: model.Focus, ord: usize, is_cursor: bool, focused: bool) Sel {
    if (is_cursor) return selOf(true, focused);
    if (app.rowInRange(render_focus, ord)) return .inactive;
    return .none;
}

/// Apply the selection highlight (background, and bold when focused) to `base`.
fn applySel(base: *vaxis.Style, sel: Sel) void {
    switch (sel) {
        .none => {},
        .active => {
            base.bg = .{ .index = ui_theme.selected_bg };
            base.bold = true;
        },
        .inactive => base.bg = .{ .index = ui_theme.inactive_selected_bg },
    }
}

fn drawSelectable(win: vaxis.Window, row: u16, text: []const u8, style: vaxis.Style, sel: Sel) void {
    var draw_style = style;
    applySel(&draw_style, sel);
    if (sel != .none) fillRow(win, row, draw_style);
    print(win, row, 0, text, draw_style);
}

fn print(win: vaxis.Window, row: u16, col: u16, text: []const u8, style: vaxis.Style) void {
    _ = printSpan(win, row, col, text, style);
}

/// Width-aware horizontal scroll for a single-line text field. Measures the caret
/// in display cells (grapheme clusters via `gwidth`), so the caret and the
/// field's own scroll land on the right column after wide (CJK) characters.
/// Returns the byte offset to start drawing `line` from, the caret's column
/// within the field, and the display-column origin the caller stores for the next
/// frame. For ASCII every column equals its byte offset, so Latin fields behave
/// exactly as before.
const FieldScroll = struct { origin: usize, view: u16, col_origin: usize };
fn fieldScroll(line: []const u8, caret: usize, width: usize, prev_col_origin: usize) FieldScroll {
    const col = app_mod.displayColumn(line, @min(caret, line.len));
    const sc = app_mod.viewScroll(prev_col_origin, width, col);
    const origin = app_mod.byteAtColumn(line, sc.origin);
    const view: u16 = @intCast(col - app_mod.displayColumn(line, origin));
    return .{ .origin = origin, .view = view, .col_origin = sc.origin };
}

/// Horizontal scroll offset (cells) applied by `printSpan`/`printGlyph` to the
/// current row: the first `row_h_off` columns are skipped and the rest shift
/// left, so list rows pan with H/L. A panel's draw sets it (and resets to 0 via
/// `endListPan`); it is 0 everywhere else — the footer, popups, borders, titles.
var row_h_off: u16 = 0;
/// Widest absolute column reached since the last reset, so a panel can learn its
/// content width from the render pass (to bound horizontal scrolling).
var row_max_col: u16 = 0;

/// Begin horizontal panning for a list panel: load its offset into the row
/// primitives and reset the content-width tracker. Pair with `endListPan`.
fn beginListPan(app: *app_mod.App, focus: model.Focus) void {
    row_max_col = 0;
    row_h_off = if (app.listView(focus)) |lv| lv.hscroll else 0;
}

/// End panning: record the measured content width and inner width (so H/L can
/// bound the offset), then clear `row_h_off` so later drawing never pans.
fn endListPan(app: *app_mod.App, focus: model.Focus, inner_w: u16) void {
    if (app.listView(focus)) |lv| {
        lv.content_width = row_max_col;
        lv.view_w = inner_w;
    }
    row_h_off = 0;
}

/// Write one cell of absolute column `abs_col`, shifted left by `row_h_off`;
/// skipped when it falls off the left or right edge. Tracks the widest column.
fn emitRowCell(win: vaxis.Window, abs_col: u16, row: u16, grapheme: []const u8, width: u16, style: vaxis.Style) void {
    if (abs_col >= row_h_off) {
        const sc = abs_col - row_h_off;
        if (sc < win.width) win.writeCell(sc, row, .{ .char = .{ .grapheme = grapheme, .width = @intCast(width) }, .style = style });
    }
    if (abs_col + width > row_max_col) row_max_col = abs_col + width;
}

/// Like `print`, but returns the column after the last cell written so spans
/// (including static UTF-8 glyphs via `printGlyph`) can be composed on a row.
/// Columns are absolute (pre-`row_h_off`), so composition is unaffected by
/// horizontal scrolling; the full row is walked (even past the right edge) so
/// `row_max_col` reflects the true content width.
fn printSpan(win: vaxis.Window, row: u16, col: u16, text: []const u8, style: vaxis.Style) u16 {
    if (row >= win.height) return col;
    var out_col = col;
    var i: usize = 0;
    while (i < text.len) {
        const byte = text[i];
        if (byte == '\n' or byte == '\r') break;
        if (byte == '\t') {
            var spaces: u8 = 0;
            while (spaces < 4) : (spaces += 1) {
                emitRowCell(win, out_col, row, " ", 1, style);
                out_col += 1;
            }
            i += 1;
            continue;
        }
        const dc = decodeCell(win, text, i);
        emitRowCell(win, out_col, row, dc.grapheme, dc.width, style);
        out_col += dc.width;
        i += dc.len;
    }
    return out_col;
}

fn clampU8(v: u32) u8 {
    return @intCast(@min(v, 255));
}

/// Update `style` from one ANSI SGR escape's parameters (the bytes between
/// `ESC[` and the final `m`), resetting to `base` on code 0 / empty. Supports
/// the attributes git emits: bold/dim/italic/underline/reverse, the 8 basic and
/// 8 bright colors, and the 256-color (`38;5;n`) and truecolor (`38;2;r;g;b`)
/// extended forms for both foreground and background.
fn applySgr(style: *vaxis.Style, base: vaxis.Style, params: []const u8) void {
    var codes: [24]u32 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, params, ';');
    while (it.next()) |tok| {
        if (n >= codes.len) break;
        codes[n] = if (tok.len == 0) 0 else (std.fmt.parseInt(u32, tok, 10) catch 0);
        n += 1;
    }
    if (n == 0) {
        style.* = base; // a bare ESC[m is a reset
        return;
    }
    var k: usize = 0;
    while (k < n) : (k += 1) {
        switch (codes[k]) {
            0 => style.* = base,
            1 => style.bold = true,
            2 => style.dim = true,
            3 => style.italic = true,
            4 => style.ul_style = .single,
            5, 6 => style.blink = true,
            7 => style.reverse = true,
            8 => style.invisible = true,
            9 => style.strikethrough = true,
            22 => {
                style.bold = false;
                style.dim = false;
            },
            23 => style.italic = false,
            24 => style.ul_style = .off,
            25 => style.blink = false,
            27 => style.reverse = false,
            28 => style.invisible = false,
            29 => style.strikethrough = false,
            30...37 => style.fg = .{ .index = clampU8(codes[k] - 30) },
            38 => {
                if (k + 2 < n and codes[k + 1] == 5) {
                    style.fg = .{ .index = clampU8(codes[k + 2]) };
                    k += 2;
                } else if (k + 4 < n and codes[k + 1] == 2) {
                    style.fg = .{ .rgb = .{ clampU8(codes[k + 2]), clampU8(codes[k + 3]), clampU8(codes[k + 4]) } };
                    k += 4;
                }
            },
            39 => style.fg = .default,
            40...47 => style.bg = .{ .index = clampU8(codes[k] - 40) },
            48 => {
                if (k + 2 < n and codes[k + 1] == 5) {
                    style.bg = .{ .index = clampU8(codes[k + 2]) };
                    k += 2;
                } else if (k + 4 < n and codes[k + 1] == 2) {
                    style.bg = .{ .rgb = .{ clampU8(codes[k + 2]), clampU8(codes[k + 3]), clampU8(codes[k + 4]) } };
                    k += 4;
                }
            },
            49 => style.bg = .default,
            90...97 => style.fg = .{ .index = clampU8(codes[k] - 90 + 8) },
            100...107 => style.bg = .{ .index = clampU8(codes[k] - 100 + 8) },
            else => {},
        }
    }
}

/// Draw one selectable content row of a read-only dialog: record its text (so
/// the mouse handler can map clicks to it and copy the span) and render it with
/// any active selection highlight. Dialog text is plain, so `printAnsi` just
/// draws it verbatim while shading the selected `[lo, hi)` columns.
/// `drawDialogRow` for a row that `wrapText` cut from `source`: recording the
/// source lets a copy rejoin the rows as the original text reads, instead of
/// with a line break wherever the dialog wrapped it.
fn drawWrappedRow(win: vaxis.Window, app: *app_mod.App, win_row: u16, text: []const u8, source: []const u8, base: vaxis.Style) void {
    drawDialogRow(win, app, win_row, text, base);
    app.setDialogRowSource(win_row, source);
}

fn drawDialogRow(win: vaxis.Window, app: *app_mod.App, win_row: u16, text: []const u8, base: vaxis.Style) void {
    app.setDialogRow(win_row, text);
    var lo: u16 = 0;
    var hi: u16 = 0;
    if (app.dialogRowSelection(win_row)) |s| {
        lo = s.lo;
        hi = s.hi;
    }
    printAnsi(win, win_row, text, base, lo, hi, 0);
}

/// Render one line into `win` at `row`, interpreting ANSI SGR escape sequences
/// (git's `--color=always` output) as styles instead of printing them as raw
/// bytes. Non-SGR CSI sequences are skipped. `base` is the default/reset style.
/// Like `printSpan`, one cell is written per byte (ASCII-oriented). `h_off` is
/// the horizontal scroll offset: the first `h_off` visible columns are skipped
/// (their SGR state is still tracked), and the rest shift left by `h_off`. Cells
/// whose on-screen column falls in `[sel_lo, sel_hi)` get the selection
/// background (mouse text selection); pass an empty range (0,0) for none.
fn printAnsi(win: vaxis.Window, row: u16, line: []const u8, base: vaxis.Style, sel_lo: u16, sel_hi: u16, h_off: u16) void {
    printAnsiEmph(win, row, line, base, sel_lo, sel_hi, h_off, &.{}, 0, std.math.maxInt(u16), false);
}

/// Like `printAnsi`, but the ref decoration (git's bold magenta branch/tag
/// names) is drawn as a label badge — magenta background, light text — so it
/// stays readable over the cursor row and reads like a label (issue #28). Used
/// by the commit-graph viewer, the only place that carries those decorations.
fn printAnsiRefBadged(win: vaxis.Window, row: u16, line: []const u8, base: vaxis.Style, sel_lo: u16, sel_hi: u16, h_off: u16) void {
    printAnsiEmph(win, row, line, base, sel_lo, sel_hi, h_off, &.{}, 0, std.math.maxInt(u16), true);
}

/// True when a style is git's decoration magenta: the graph format assigns
/// branch/tag names a *bold* magenta (`%C(bold magenta)`). The `--graph` lane
/// colours also cycle through a non-bold magenta, so the bold flag is what keeps
/// a magenta merge lane from being mistaken for a ref label.
fn cellFgIsMagenta(s: vaxis.Style) bool {
    if (!s.bold) return false;
    return switch (s.fg) {
        .index => |ix| ix == 5,
        else => false,
    };
}

/// Like `printAnsi`, plus word-level emphasis: cells whose character ordinal
/// falls in `emph` get `emph_bg` as their background, to make the changed words
/// in a diff line stand out. The mouse selection background takes precedence.
///
/// Emphasis is matched by character ordinal (`co`, one per rendered codepoint /
/// tab-space), not visual column, so it stays aligned through wide characters
/// (CJK, emoji), combining marks and zero-width codepoints: `worddiff` counts
/// characters the same way this loop draws them, whatever each one's width.
fn printAnsiEmph(win: vaxis.Window, row: u16, line: []const u8, base: vaxis.Style, sel_lo: u16, sel_hi: u16, h_off: u16, emph: []const worddiff.Span, emph_bg: u8, max_cols: u16, ref_badge: bool) void {
    if (row >= win.height) return;
    var style = base;
    var vis_col: u16 = 0; // column in the unscrolled line
    var char_ord: u16 = 0; // character ordinal (for emphasis matching)
    var i: usize = 0;
    // Emit one cell of unscrolled column `vc`, shifted left by `h`; skip it if
    // it falls off the left (vc < h) or right edge. `co` is the cell's character
    // ordinal, matched against the emphasis spans.
    const emit = struct {
        fn f(w: vaxis.Window, vc: u16, co: u16, h: u16, r: u16, g: []const u8, width: u16, s: vaxis.Style, lo: u16, hi: u16, em: []const worddiff.Span, ebg: u8, badge: bool) void {
            if (vc < h) return;
            const c = vc - h;
            if (c >= w.width) return;
            var cell_style = s;
            // Ref decoration as a label: the graph draws branch/tag names in a
            // fixed bold magenta (index 5), which is hard to read as coloured
            // text over the blue cursor row. Flip those cells to a magenta
            // background with light text so they read like a badge on any row
            // background (issue #28).
            if (badge and cellFgIsMagenta(s)) {
                // Dark text on the magenta fill reads well whether the terminal's
                // magenta is dark (e.g. #8E44AD) or a light pastel; white would
                // wash out on a light magenta.
                cell_style.bg = .{ .index = 5 };
                cell_style.fg = .{ .index = 0 };
                cell_style.bold = false;
            }
            // Word-level highlight background for a changed word...
            for (em) |sp| {
                if (co >= sp.start and co < sp.end) {
                    cell_style.bg = .{ .index = ebg };
                    break;
                }
            }
            // ...but an active mouse text selection overrides it.
            if (c >= lo and c < hi) cell_style.bg = .{ .index = ui_theme.selected_bg };
            w.writeCell(c, r, .{ .char = .{ .grapheme = g, .width = @intCast(width) }, .style = cell_style });
        }
    }.f;
    // Draw at most `max_cols` cells past `h_off` (a wrapped segment's width), and
    // never past the panel edge.
    const last_col: usize = @as(usize, h_off) + @min(win.width, max_cols);
    while (i < line.len and vis_col < last_col) {
        const byte = line[i];
        if (byte == 0x1b) {
            // CSI: ESC [ params... final(0x40-0x7e). Other escapes: drop ESC.
            if (i + 1 < line.len and line[i + 1] == '[') {
                var j = i + 2;
                while (j < line.len and !(line[j] >= 0x40 and line[j] <= 0x7e)) j += 1;
                if (j >= line.len) break; // truncated sequence
                if (line[j] == 'm') applySgr(&style, base, line[i + 2 .. j]);
                i = j + 1;
            } else {
                i += 1;
            }
            continue;
        }
        if (byte == '\r') {
            i += 1;
            continue;
        }
        if (byte == '\t') {
            var spaces: u8 = 0;
            while (spaces < 4 and vis_col < last_col) : (spaces += 1) {
                emit(win, vis_col, char_ord, h_off, row, " ", 1, style, sel_lo, sel_hi, emph, emph_bg, ref_badge);
                vis_col += 1;
                char_ord += 1;
            }
            i += 1;
            continue;
        }
        const dc = decodeCell(win, line, i);
        emit(win, vis_col, char_ord, h_off, row, dc.grapheme, dc.width, style, sel_lo, sel_hi, emph, emph_bg, ref_badge);
        vis_col += dc.width;
        char_ord += 1;
        i += dc.len;
    }
}

/// Word-wrap `text` to `width` cells, writing each resulting line (a substring
/// of `text`) into `out` and returning the count. Breaks on existing newlines,
/// prefers to break at spaces, and hard-breaks words longer than `width`, so
/// confirmation/message popups stay readable instead of being clipped at the boundary.
fn wrapText(text: []const u8, width: u16, out: [][]const u8) usize {
    if (out.len == 0) return 0;
    if (text.len == 0) {
        out[0] = text;
        return 1;
    }
    if (width == 0) {
        out[0] = text;
        return 1;
    }
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len and n < out.len) {
        const line_start = i;
        var last_space: ?usize = null;
        var j = i;
        var line_end: usize = undefined;
        var next: usize = undefined;
        while (true) {
            if (j >= text.len) {
                line_end = text.len;
                next = text.len;
                break;
            }
            if (text[j] == '\n') {
                line_end = j;
                next = j + 1; // consume the newline
                break;
            }
            if (j - line_start >= width) {
                if (text[j] == ' ') {
                    line_end = j; // a word ended exactly at the boundary
                    next = j + 1;
                } else if (last_space) |sp| {
                    line_end = sp; // break at the last space that fit
                    next = sp + 1;
                } else {
                    line_end = j; // hard break inside a long word
                    next = j;
                }
                break;
            }
            if (text[j] == ' ') last_space = j;
            j += 1;
        }
        out[n] = text[line_start..line_end];
        n += 1;
        i = next;
    }
    return n;
}

/// Write a single static UTF-8 glyph (e.g. an arrow) as one cell. The grapheme
/// must be a stable slice — vaxis stores it by reference until render. Honors
/// `row_h_off` so glyphs in list rows pan with the rest of the row.
fn printGlyph(win: vaxis.Window, row: u16, col: u16, grapheme: []const u8, style: vaxis.Style) u16 {
    if (row < win.height) {
        emitRowCell(win, col, row, grapheme, 1, style);
        return col + 1;
    }
    return col;
}

fn fillRow(win: vaxis.Window, row: u16, style: vaxis.Style) void {
    if (row >= win.height) return;
    var col: u16 = 0;
    while (col < win.width) : (col += 1) {
        win.writeCell(col, row, .{
            .char = .{ .grapheme = " ", .width = 1 },
            .style = style,
        });
    }
}

fn diffStyle(line: []const u8) vaxis.Style {
    const st = styles();
    if (std.mem.startsWith(u8, line, "+") and !std.mem.startsWith(u8, line, "+++")) return st.added;
    if (std.mem.startsWith(u8, line, "-") and !std.mem.startsWith(u8, line, "---")) return st.removed;
    if (std.mem.startsWith(u8, line, "@@")) return st.hunk;
    if (std.mem.startsWith(u8, line, "diff ") or std.mem.startsWith(u8, line, "commit ")) return st.header;
    return st.normal;
}

const StyleSet = struct {
    normal: vaxis.Style,
    muted: vaxis.Style,
    title: vaxis.Style,
    active_title: vaxis.Style,
    active_border: vaxis.Style,
    inactive_border: vaxis.Style,
    staged: vaxis.Style,
    unstaged: vaxis.Style,
    warning: vaxis.Style,
    added: vaxis.Style,
    removed: vaxis.Style,
    hunk: vaxis.Style,
    header: vaxis.Style,
    hash: vaxis.Style,
    bottom: vaxis.Style,
    bottom_accent: vaxis.Style,
    hint_key: vaxis.Style,
    hint_desc: vaxis.Style,
};

fn styles() StyleSet {
    const t = ui_theme;
    return .{
        .normal = .{ .fg = .default },
        // De-emphasised secondary text (empty-state labels, breadcrumbs, tab
        // separators, ...). Uses the terminal's own foreground dimmed rather than
        // a fixed grey index, so it stays legible on any background instead of
        // collapsing into a dark theme's backdrop.
        .muted = .{ .fg = .default, .dim = true },
        .title = .{ .fg = .{ .index = t.title } },
        .active_title = .{ .fg = .{ .index = t.active }, .bold = true },
        .active_border = .{ .fg = .{ .index = t.active }, .bold = true },
        .inactive_border = .{ .fg = .{ .index = t.inactive_border } },
        .staged = .{ .fg = .{ .index = t.staged } },
        .unstaged = .{ .fg = .{ .index = t.unstaged } },
        .warning = .{ .fg = .{ .index = t.warning }, .bold = true },
        .added = .{ .fg = .{ .index = t.added } },
        .removed = .{ .fg = .{ .index = t.removed } },
        .hunk = .{ .fg = .{ .index = t.hunk } },
        .header = .{ .fg = .{ .index = t.header }, .bold = true },
        .hash = .{ .fg = .{ .index = t.hash } },
        .bottom = .{ .fg = .{ .index = 15 }, .bg = .{ .index = 0 } },
        .bottom_accent = .{ .fg = .{ .index = t.accent }, .bg = .{ .index = 0 }, .bold = true },
        .hint_key = .{ .fg = .{ .index = t.footer_key }, .bg = .{ .index = 0 }, .bold = true },
        .hint_desc = .{ .fg = .{ .index = t.footer }, .bg = .{ .index = 0 } },
    };
}

const ascii_table: [128][1]u8 = initAsciiTable();

fn initAsciiTable() [128][1]u8 {
    var table: [128][1]u8 = undefined;
    for (0..128) |i| {
        table[i][0] = @intCast(i);
    }
    return table;
}

// A frame-scoped arena for multibyte grapheme bytes. vaxis stores a cell's
// grapheme slice by reference and only reads it during the flush (where it
// copies the bytes into its own screen_last storage), so these bytes just need
// to outlive the current frame's render+flush. Reset at the top of `render`.
// ASCII goes through the static `ascii_table` and never touches this.
var grapheme_arena: [64 * 1024]u8 = undefined;
var grapheme_used: usize = 0;

fn resetGraphemeArena() void {
    grapheme_used = 0;
}

/// Copy `bytes` into the frame arena, returning a stable slice, or null when the
/// arena is full (the caller then falls back to '?').
fn stashGrapheme(bytes: []const u8) ?[]const u8 {
    if (grapheme_used + bytes.len > grapheme_arena.len) return null;
    const dst = grapheme_arena[grapheme_used .. grapheme_used + bytes.len];
    @memcpy(dst, bytes);
    grapheme_used += bytes.len;
    return dst;
}

/// One display cell decoded from `text` at byte `i`. An ASCII printable maps to
/// the static table; a well-formed UTF-8 sequence is copied into the frame arena
/// and measured with `gwidth`; anything else (a control byte, invalid UTF-8, or a
/// full arena) becomes '?'. `len` is the bytes consumed, `width` the columns.
const DecodedCell = struct { grapheme: []const u8, len: usize, width: u16 };

fn decodeCell(win: vaxis.Window, text: []const u8, i: usize) DecodedCell {
    const b = text[i];
    if (b < 0x80) {
        // ASCII printables use the static table (no arena, no lifetime worry);
        // control bytes render as '?'.
        if (b >= 32 and b < 127) return .{ .grapheme = ascii_table[b][0..1], .len = 1, .width = 1 };
        return .{ .grapheme = "?", .len = 1, .width = 1 };
    }
    // Reject an ill-formed lead byte before touching the grapheme segmenter.
    const first_len = utf8CellLen(text, i) orelse return .{ .grapheme = "?", .len = 1, .width = 1 };
    // Consume a whole grapheme cluster, so a base character plus a variation
    // selector, ZWJ sequence or combining mark stays one cell measured once,
    // instead of splitting into pieces (which desynced the width from the wrap
    // pass and mangled, e.g., an emoji followed by U+FE0F).
    var it = vaxis.unicode.graphemeIterator(text[i..]);
    const g = it.next() orelse return .{ .grapheme = text[i .. i + first_len], .len = first_len, .width = 1 };
    const seq_len = if (g.len >= first_len) g.len else first_len;
    const stored = stashGrapheme(text[i .. i + seq_len]) orelse return .{ .grapheme = "?", .len = seq_len, .width = 1 };
    const w = win.gwidth(stored);
    return .{ .grapheme = stored, .len = seq_len, .width = if (w == 0) 1 else w };
}

/// The length of the valid UTF-8 sequence starting at `text[i]`, or null when the
/// lead byte is invalid or the sequence is truncated / ill-formed (the caller
/// then emits a single '?' and advances one byte).
fn utf8CellLen(text: []const u8, i: usize) ?usize {
    const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch return null;
    if (i + seq_len > text.len) return null;
    _ = std.unicode.utf8Decode(text[i .. i + seq_len]) catch return null;
    return seq_len;
}

// Static UTF-8 glyphs (stable storage for vaxis grapheme references).
const glyph_to_branch = "→"; // U+2192
const glyph_ahead = "↑"; // U+2191 (commits to push)
const glyph_behind = "↓"; // U+2193 (commits to pull)
const glyph_uptodate = "✓"; // U+2713
const glyph_collapsed = "▸"; // U+25B8
const glyph_focus_pointer = "◀"; // U+25C0 (marks the help section for the current context)
const glyph_expanded = "▾"; // U+25BE
const glyph_diff_base = "◆"; // U+25C6 (the diffing-mode base marker)
const glyph_prompt = "▶"; // U+25B6 (the mirror of ◀; the help search prompt)
const indent_spaces: [32]u8 = @splat(' ');

/// Render ahead/behind status: `↓2↑3`, `✓` when in sync, or `(unpushed)`
/// when the branch has no upstream (never pushed). Returns the next column.
fn drawBranchStatus(win: vaxis.Window, row: u16, col: u16, base: vaxis.Style, has_upstream: bool, ahead: usize, behind: usize) u16 {
    if (!has_upstream) return printSpan(win, row, col, "(unpushed)", dimmed(base));
    if (ahead == 0 and behind == 0) return printGlyph(win, row, col, glyph_uptodate, withFg(base, 10));

    var c = col;
    var buf: [16]u8 = undefined;
    if (behind > 0) {
        c = printGlyph(win, row, c, glyph_behind, withFg(base, 9));
        c = printSpan(win, row, c, std.fmt.bufPrint(&buf, "{d}", .{behind}) catch "", withFg(base, 9));
    }
    if (ahead > 0) {
        c = printGlyph(win, row, c, glyph_ahead, withFg(base, 10));
        c = printSpan(win, row, c, std.fmt.bufPrint(&buf, "{d}", .{ahead}) catch "", withFg(base, 10));
    }
    return c;
}

/// Copy a style with a different foreground colour index, preserving bg/bold
/// (so highlighted rows keep their background).
fn withFg(base: vaxis.Style, index: u8) vaxis.Style {
    var s = base;
    s.fg = .{ .index = index };
    return s;
}

/// De-emphasise an inline span while keeping it legible on any background: the
/// terminal's own foreground, dimmed, instead of a fixed grey (matches the
/// `muted` style). Preserves the base's background so it works on a selected row.
fn dimmed(base: vaxis.Style) vaxis.Style {
    var s = base;
    s.fg = .default;
    s.dim = true;
    return s;
}

test "recencyStr rounds like git --date=relative" {
    const now: i64 = 2_000_000_000;
    var buf: [8]u8 = undefined;
    const day: i64 = 86400;
    try std.testing.expectEqualStrings("", recencyStr(&buf, 0, now)); // unknown
    try std.testing.expectEqualStrings("0s", recencyStr(&buf, now, now));
    try std.testing.expectEqualStrings("30s", recencyStr(&buf, now - 30, now));
    try std.testing.expectEqualStrings("2m", recencyStr(&buf, now - 90, now)); // 90s -> 2 minutes
    try std.testing.expectEqualStrings("2h", recencyStr(&buf, now - 7200, now));
    try std.testing.expectEqualStrings("3d", recencyStr(&buf, now - 3 * day, now));
    try std.testing.expectEqualStrings("3w", recencyStr(&buf, now - 20 * day, now));
    try std.testing.expectEqualStrings("2M", recencyStr(&buf, now - 70 * day, now));
    try std.testing.expectEqualStrings("1y", recencyStr(&buf, now - 365 * day, now));
    // The case that floor got wrong: ~2 years reads "2y", not "1y".
    try std.testing.expectEqualStrings("2y", recencyStr(&buf, now - 730 * day, now));
}

test "markHeadNode swaps the first graph node for the hollow HEAD marker" {
    var buf: [64]u8 = undefined;
    // A plain node row: the '*' becomes '○'.
    try std.testing.expectEqualStrings("\u{25CB} abc1234 subject", markHeadNode("* abc1234 subject", &buf));
    // A node preceded by other lanes' pipes: only the '*' is swapped.
    try std.testing.expectEqualStrings("| | \u{25CB} deadbee x", markHeadNode("| | * deadbee x", &buf));
    // An ANSI-coloured node: the ESC…m sequence is skipped, the '*' after it swapped.
    try std.testing.expectEqualStrings("\x1b[31m\u{25CB}\x1b[m feedface", markHeadNode("\x1b[31m*\x1b[m feedface", &buf));
    // A connector row (no node) is returned unchanged.
    try std.testing.expectEqualStrings("| |", markHeadNode("| |", &buf));
    // Too small a buffer: fall back to the original line rather than overrun.
    var tiny: [4]u8 = undefined;
    try std.testing.expectEqualStrings("* abc1234", markHeadNode("* abc1234", &tiny));
}

test "every help-section keyword matches a real help header" {
    const isHeader = struct {
        fn f(line: []const u8) bool {
            return line.len > 0 and line[0] != ' ';
        }
    }.f;
    // Every (focus, staging) the app can be in must map to a keyword that is a
    // prefix of an actual help section header — otherwise the auto-scroll/
    // highlight would silently find nothing.
    const cases = [_]struct { focus: model.Focus, staging: bool }{
        .{ .focus = .status, .staging = false },
        .{ .focus = .files, .staging = false },
        .{ .focus = .files, .staging = true },
        .{ .focus = .branches, .staging = false },
        .{ .focus = .commits, .staging = false },
        .{ .focus = .stash, .staging = false },
        .{ .focus = .main, .staging = false },
    };
    for (cases) |c| {
        const kw = app_mod.helpSectionKeyword(c.focus, c.staging) orelse continue;
        var found = false;
        for (help_lines) |line| {
            if (isHeader(line) and std.mem.startsWith(u8, line, kw)) {
                found = true;
                break;
            }
        }
        try std.testing.expect(found);
    }
}

test "footer hints have no key contradictions per stage" {
    const has = struct {
        fn f(hay: []const u8, needle: []const u8) bool {
            return std.mem.indexOf(u8, hay, needle) != null;
        }
    }.f;

    // Branches list: `R` renames here, so the footer must advertise rename and
    // must NOT also claim "R refresh" (the global key is shadowed).
    inline for ([_]app_mod.BranchesTab{ .local, .remotes, .tags }) |tab| {
        const s = footerHints(.{ .focus = .branches, .branches_tab = tab });
        try std.testing.expect(!has(s, "R refresh"));
    }
    // Only the local tab renames with `R`; the others leave it unbound rather
    // than claiming refresh.
    try std.testing.expect(has(footerHints(.{ .focus = .branches, .branches_tab = .local }), "R rename"));
    // Local tab advertises checkout-by-name (`c`).
    try std.testing.expect(has(footerHints(.{ .focus = .branches, .branches_tab = .local }), "by-name"));

    // Everywhere `R` actually refreshes, the global suffix advertises it.
    inline for ([_]model.Focus{ .status, .files, .commits, .stash, .main }) |f| {
        try std.testing.expect(has(footerHints(.{ .focus = f }), "R refresh"));
    }
    // The Branches drill re-binds `R` to refresh, so its footer keeps the hint.
    try std.testing.expect(has(footerHints(.{ .focus = .branches, .branch_commits = true }), "R refresh"));

    // Status: `@ log` lives in the global suffix only — not duplicated.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, footerHints(.{ .focus = .status }), "@ log"));

    // Commits: drilling into a commit's files is the headline action.
    try std.testing.expect(has(footerHints(.{ .focus = .commits }), "enter files"));

    // Commit-files (patch building): both the Commits and Branches drills show
    // the same accurate hints — toggle file, pick lines, patch menu — and never
    // the stale "enter diff".
    const cf_commits = footerHints(.{ .focus = .commits, .commits_files = true });
    const cf_branches = footerHints(.{ .focus = .branches, .branch_commits = true, .branch_files = true });
    inline for ([_][]const u8{ cf_commits, cf_branches }) |s| {
        try std.testing.expect(has(s, "toggle file"));
        try std.testing.expect(has(s, "pick lines"));
        try std.testing.expect(has(s, "^p patch"));
        try std.testing.expect(!has(s, "enter diff"));
    }

    // Patch line view advertises the patch menu to apply/reset the selection.
    try std.testing.expect(has(footerHints(.{ .staging_patch = true }), "^p patch"));

    // The Diff panel advertises horizontal scrolling (H/L) and the wrap toggle.
    try std.testing.expect(has(footerHints(.{ .focus = .main }), "H/L"));
    try std.testing.expect(has(footerHints(.{ .focus = .main }), "^w wrap"));
    try std.testing.expect(has(footerHints(.{ .focus = .main, .fullscreen = true }), "^w wrap"));

    // `e edit` is advertised wherever editing the file works: Files, the
    // staging and patch views, a commit's file list, and the Diff panel of a
    // working-tree file — but NOT the plain Diff panel (a commit/branch diff).
    try std.testing.expect(has(footerHints(.{ .focus = .files }), "e edit"));
    try std.testing.expect(has(footerHints(.{ .staging = true, .focus = .main }), "e edit"));
    try std.testing.expect(has(footerHints(.{ .staging_patch = true, .focus = .main }), "e edit"));
    try std.testing.expect(has(footerHints(.{ .focus = .commits, .commits_files = true }), "e edit"));
    try std.testing.expect(has(footerHints(.{ .focus = .main, .main_file = true }), "e edit"));
    try std.testing.expect(!has(footerHints(.{ .focus = .main }), "e edit"));

    // The Diff panel advertises the fullscreen toggle, reflecting its state.
    try std.testing.expect(has(footerHints(.{ .focus = .main }), "z full"));
    try std.testing.expect(has(footerHints(.{ .focus = .main, .fullscreen = true }), "z exit full"));

    // Over a working-tree file, the Diff panel advertises `enter` → staging;
    // a plain commit/branch diff does not (enter does nothing there).
    try std.testing.expect(has(footerHints(.{ .focus = .main, .main_file = true }), "enter stage"));
    try std.testing.expect(!has(footerHints(.{ .focus = .main }), "enter stage"));

    // Conflict state (Files panel): advertises the resolve/continue keys, and
    // must NOT promise "esc back" — the panel is top-level during a conflict,
    // so esc has nothing to back out to.
    const conflict = footerHints(.{ .focus = .files, .conflict = true });
    try std.testing.expect(has(conflict, "resolve"));
    try std.testing.expect(has(conflict, "continue/abort"));
    try std.testing.expect(!has(conflict, "esc back"));

    // "esc back" must appear only where esc actually backs out of a sub-view
    // (drills, staging, the main diff) — never at a top-level panel where esc
    // is inert.
    const top_level = [_]FooterCtx{
        .{ .focus = .status },
        .{ .focus = .files },
        .{ .focus = .files, .conflict = true },
        .{ .focus = .commits },
        .{ .focus = .stash },
        .{ .focus = .branches, .branches_tab = .local },
        .{ .focus = .branches, .branches_tab = .remotes },
        .{ .focus = .branches, .branches_tab = .tags },
        .{ .focus = .files, .files_tab = .worktrees },
        .{ .focus = .files, .files_tab = .submodules },
    };
    for (top_level) |c| try std.testing.expect(!has(footerHints(c), "esc back"));
    const sub_view = [_]FooterCtx{
        .{ .focus = .main },
        .{ .staging = true, .focus = .main },
        .{ .staging_patch = true, .focus = .main },
        .{ .focus = .commits, .commits_files = true },
        .{ .focus = .branches, .branch_commits = true },
        .{ .focus = .branches, .branch_commits = true, .branch_files = true },
    };
    for (sub_view) |c| try std.testing.expect(has(footerHints(c), "esc back"));

    // Every reachable stage yields a non-empty footer (the `.branches`
    // arm of the final switch is `unreachable` — exercised only via the
    // dedicated branches block above).
    try std.testing.expect(footerHints(.{ .focus = .main }).len > 0);
}

test "scrollbar thumb sizes and positions to the content" {
    // Content fits the track → no scrollbar.
    try std.testing.expect(scrollbarThumb(10, 5, 0) == null);
    try std.testing.expect(scrollbarThumb(10, 10, 0) == null);

    // 10 of 100 visible → a 1-row thumb that travels the full track.
    {
        const top = scrollbarThumb(10, 100, 0).?;
        try std.testing.expectEqual(@as(usize, 0), top.start);
        try std.testing.expectEqual(@as(usize, 1), top.size);
        const bot = scrollbarThumb(10, 100, 90).?; // max scroll
        try std.testing.expectEqual(@as(usize, 9), bot.start); // sits at the bottom
        try std.testing.expectEqual(@as(usize, 1), bot.size);
    }

    // Half visible → a thumb half the track tall.
    {
        const t = scrollbarThumb(10, 20, 0).?;
        try std.testing.expectEqual(@as(usize, 5), t.size);
        try std.testing.expectEqual(@as(usize, 0), t.start);
        const b = scrollbarThumb(10, 20, 10).?; // max scroll
        try std.testing.expectEqual(@as(usize, 5), b.start); // start+size == track
    }

    // Over-scrolled position is clamped to the bottom.
    try std.testing.expectEqual(@as(usize, 9), scrollbarThumb(10, 100, 9999).?.start);
}

test "hintRowsNeeded wraps whole groups and counts rows" {
    const hints = "j/k move  h/l panel  space stage  c commit  q quit";
    // Everything on one line when it fits.
    try std.testing.expectEqual(@as(u16, 1), hintRowsNeeded(200, 0, hints));
    // A single group never gets split, so any width holds at least the widest group.
    try std.testing.expectEqual(@as(u16, 1), hintRowsNeeded(200, 0, "only one group here"));

    // 25 columns: groups pack left-to-right, wrapping when the next would overflow.
    //   row0: "j/k move  h/l panel"      (19)
    //   row1: "space stage  c commit"    (21)
    //   row2: "q quit"                   (6)
    try std.testing.expectEqual(@as(u16, 3), hintRowsNeeded(25, 0, hints));

    // A leading status message pushes the first row's start column right, so the
    // first group already wraps once the offset eats the width.
    try std.testing.expect(hintRowsNeeded(25, 20, hints) > hintRowsNeeded(25, 0, hints));
}

test "stableFooterRows reserves the busiest panel, capped, and only width moves it" {
    const full = std.math.maxInt(u16);
    // Wide enough that every panel's hints fit one line → a single row.
    try std.testing.expectEqual(@as(u16, 1), stableFooterRows(1000, 2, 0));
    try std.testing.expectEqual(@as(u16, 1), stableFooterRows(1000, full, 0));

    // Narrow: something wraps, so the reserved height grows — but the cap holds.
    try std.testing.expectEqual(@as(u16, 1), stableFooterRows(60, 1, 0)); // disabled/one-row cap
    try std.testing.expectEqual(@as(u16, 2), stableFooterRows(60, 2, 0)); // capped at 2
    try std.testing.expect(stableFooterRows(60, full, 0) >= 2); // full: as tall as needed

    // The result never exceeds the cap and is always at least one row.
    var w: u16 = 50;
    while (w <= 400) : (w += 10) {
        const r = stableFooterRows(w, 3, 0);
        try std.testing.expect(r >= 1 and r <= 3);
    }
}

test "footer reserve covers the drawn hints at every width, message or not (issue #26)" {
    // The bug: the reserve measured hints from column 0 but the draw offset them
    // past the status message, so a wider window could show fewer hints than a
    // narrower one. Reserve and draw now share `start_col`, so for every width and
    // every panel the reserved rows must be >= the rows that panel actually draws.
    const full = std.math.maxInt(u16);
    const offsets = [_]u16{ 0, 12, 30, 55 }; // no message, then wider messages
    for (offsets) |start_col| {
        var width: u16 = 50;
        while (width <= 320) : (width += 1) {
            const reserved = stableFooterRows(width, full, start_col);
            for (footer_contexts) |ctx| {
                const drawn = hintRowsNeeded(width, start_col, footerHints(ctx));
                try std.testing.expect(reserved >= drawn); // never truncates uncapped
            }
        }
    }
}

test "footer_hint_rows = 0 drops the bar in navigation but keeps a row for prompts" {
    // Disabled: normal navigation and the operation views reclaim the row...
    try std.testing.expectEqual(@as(u16, 0), footerRowsFor(.off, .normal, 80, 0));
    try std.testing.expectEqual(@as(u16, 0), footerRowsFor(.off, .operation, 80, 0));
    try std.testing.expectEqual(@as(u16, 0), footerRowsFor(.off, .conflict_resolve, 80, 0));
    // ...but a modal prompt still needs its line.
    try std.testing.expectEqual(@as(u16, 1), footerRowsFor(.off, .menu, 80, 0));
    try std.testing.expectEqual(@as(u16, 1), footerRowsFor(.off, .confirmation, 80, 0));
    try std.testing.expectEqual(@as(u16, 1), footerRowsFor(.off, .commit_prompt, 80, 0));

    // Enabled settings keep a stable height regardless of mode (no jumping).
    try std.testing.expectEqual(@as(u16, 1), footerRowsFor(.{ .rows = 1 }, .normal, 80, 0));
    try std.testing.expectEqual(footerRowsFor(.{ .rows = 2 }, .normal, 60, 0), footerRowsFor(.{ .rows = 2 }, .menu, 60, 0));
}

test "side panel heights match the weighting" {
    const body_h: u16 = 30;

    // Default (no accordion): status fixed, stash a small fixed size when not
    // focused, files/branches/commits share the rest equally. Fills body_h.
    const h = sidePanelHeights(body_h, .files, false, 2, 0, false);
    try std.testing.expectEqual(@as(u16, 5), h.status);
    try std.testing.expectEqual(@as(u16, 3), h.stash);
    try std.testing.expectEqual(body_h, h.status + h.files + h.branches + h.commits + h.stash);
    const lists_spread = @max(h.files, @max(h.branches, h.commits)) - @min(h.files, @min(h.branches, h.commits));
    try std.testing.expect(lists_spread <= 1);

    // Stash focused: it joins the weighted group and grows past the fixed 3.
    const hs = sidePanelHeights(body_h, .stash, false, 2, 0, false);
    try std.testing.expect(hs.stash > 3);
    try std.testing.expectEqual(body_h, hs.status + hs.files + hs.branches + hs.commits + hs.stash);

    // Accordion: the focused list panel is larger than the others.
    const ha = sidePanelHeights(body_h, .commits, true, 2, 0, false);
    try std.testing.expect(ha.commits > ha.files);
    try std.testing.expectEqual(body_h, ha.status + ha.files + ha.branches + ha.commits + ha.stash);

    // Each stacked filter beyond the first grows the Status panel by a row (so a
    // files+branches+commits filter shows all three lines).
    try std.testing.expectEqual(@as(u16, 6), sidePanelHeights(body_h, .files, false, 2, 1, false).status);
    try std.testing.expectEqual(@as(u16, 7), sidePanelHeights(body_h, .files, false, 2, 2, false).status);

    // Collapsed: the Status panel is a single title-bar row whatever the filter
    // count, and the reclaimed rows go to the list panels. Still fills body_h.
    const hc = sidePanelHeights(body_h, .files, false, 2, 2, true);
    try std.testing.expectEqual(@as(u16, 1), hc.status);
    try std.testing.expectEqual(body_h, hc.status + hc.files + hc.branches + hc.commits + hc.stash);
    try std.testing.expect(hc.files > h.files); // more room than the uncollapsed layout
}

test "sideSectionHeight splits the body for portrait, with floors" {
    // A tall body: the side section gets roughly `percent` of it, leaving the
    // rest for the main section.
    try std.testing.expectEqual(@as(u16, 20), sideSectionHeight(60, 34)); // 60*34/100 = 20
    // A short body: clamped to keep room for the main section and the side panels.
    try std.testing.expect(sideSectionHeight(14, 34) <= 14 - 0);
    try std.testing.expect(sideSectionHeight(14, 34) >= @min(@as(u16, 8), @as(u16, 14)));
    // The side section never eats the whole body (>= 6 rows stay for the main).
    try std.testing.expect(sideSectionHeight(40, 90) <= 40 - 6);
}

test "sidePanelHeights never overflows a tiny body" {
    // At the new small floor the heights must still sum to the body, not spill
    // past it (which would draw a panel over the footer).
    inline for (.{ 8, 9, 10, 12 }) |bh| {
        const h = sidePanelHeights(bh, .files, false, 2, 0, false);
        try std.testing.expectEqual(@as(u16, bh), h.status + h.files + h.branches + h.commits + h.stash);
    }
}

test "a high accordion weight keeps unfocused panels at the framed minimum" {
    const body_h: u16 = 30;

    // A heavy weight makes the focused panel dominate, but every unfocused list
    // panel stays at least 3 rows tall so the renderer always draws its frame
    // and title (no orphaned, border-less content). The column still fills.
    const h = sidePanelHeights(body_h, .branches, true, 15, 0, false);
    try std.testing.expect(h.files >= 3);
    try std.testing.expect(h.commits >= 3);
    try std.testing.expect(h.branches > h.files); // focused still dominates
    try std.testing.expect(h.branches > h.commits);
    try std.testing.expectEqual(body_h, h.status + h.files + h.branches + h.commits + h.stash);

    // On a column too short to frame them all, the floor is skipped rather than
    // forced (there is genuinely no room), and the heights still sum exactly.
    const tiny: u16 = 16; // status 5 + stash 3 leaves 8 for three list panels
    const ht = sidePanelHeights(tiny, .branches, true, 15, 0, false);
    try std.testing.expectEqual(tiny, ht.status + ht.files + ht.branches + ht.commits + ht.stash);
}

test "the accordion squashes unfocused panels on a short column" {
    // Short column with the accordion: the focused panel dominates and the others
    // collapse to a clean fixed size, instead of every panel's 3-row minimum
    // capping the focused one.

    // Very short (< 21): unfocused list panels collapse to a title-only 1 row,
    // the focused one takes everything else and clearly dominates.
    const short = sidePanelHeights(20, .branches, true, 10, 0, false);
    try std.testing.expectEqual(@as(u16, 1), short.files);
    try std.testing.expectEqual(@as(u16, 1), short.commits);
    try std.testing.expectEqual(@as(u16, 1), short.stash);
    try std.testing.expect(short.branches >= 8); // dominates
    try std.testing.expectEqual(@as(u16, 20), short.status + short.files + short.branches + short.commits + short.stash);

    // Moderately short (21..27): unfocused list panels keep a framed 3 rows, the
    // focused one still takes the rest.
    const med = sidePanelHeights(24, .branches, true, 10, 0, false);
    try std.testing.expectEqual(@as(u16, 3), med.files);
    try std.testing.expectEqual(@as(u16, 3), med.commits);
    try std.testing.expectEqual(@as(u16, 3), med.stash);
    try std.testing.expect(med.branches > med.files); // dominates
    try std.testing.expectEqual(@as(u16, 24), med.status + med.files + med.branches + med.commits + med.stash);

    // The squash applies regardless of the accordion setting, so the focused
    // panel stays usable on a short terminal even without it.
    const no_acc = sidePanelHeights(20, .branches, false, 2, 0, false);
    try std.testing.expectEqual(@as(u16, 1), no_acc.files);
    try std.testing.expectEqual(@as(u16, 1), no_acc.commits);
    try std.testing.expect(no_acc.branches >= 8); // focused still usable
    try std.testing.expectEqual(@as(u16, 20), no_acc.status + no_acc.files + no_acc.branches + no_acc.commits + no_acc.stash);
}

test "side panel width scales with the terminal, no fixed cap" {
    // Stays proportional (~1/3 at 33%) at any width — no stalling at 60 columns.
    try std.testing.expectEqual(@as(u16, 39), sidePanelWidth(120, 33));
    try std.testing.expectEqual(@as(u16, 66), sidePanelWidth(200, 33)); // would have been capped at 60 before
    try std.testing.expectEqual(@as(u16, 79), sidePanelWidth(240, 33));
    // The main panel always keeps at least 20 columns.
    try std.testing.expect(120 - sidePanelWidth(120, 90) >= 20);
    // A small floor keeps the panel usable on a narrow terminal.
    try std.testing.expectEqual(@as(u16, 20), sidePanelWidth(50, 33));
    // Never wider than the terminal itself: below the 20-column floor the side
    // column takes the whole width (the main panel is hidden), so the main
    // panel's `width - side_w` can never underflow. Reachable now that the
    // layout renders down to 10 columns.
    var w: u16 = 10;
    while (w < 30) : (w += 1) {
        for ([_]u8{ 0, 33, 50, 90, 100 }) |p| {
            const sw = sidePanelWidth(w, p);
            try std.testing.expect(sw <= w);
        }
    }
}

test "wrapText rows are in-order slices of the text, and what lies between them rebuilds it" {
    // A dialog copy relies on this: it rejoins wrapped rows with whatever the
    // source holds between them (a space, nothing, or a newline).
    const a = std.testing.allocator;
    const cases = [_][]const u8{
        "the quick brown fox jumps over the lazy dog",
        "a supercalifragilisticexpialidocious word is split mid-word",
        "line one\nline two\n\nafter a blank line",
        "two  spaces  between  some  words",
        "\nstarts with a newline",
        "x",
    };
    for (cases) |text| {
        for ([_]u16{ 4, 7, 12, 40 }) |width| {
            var rows: [64][]const u8 = undefined;
            const n = wrapText(text, width, &rows);
            var rebuilt: std.ArrayList(u8) = .empty;
            defer rebuilt.deinit(a);
            var prev_end: usize = 0;
            for (rows[0..n], 0..) |row, i| {
                const start = @intFromPtr(row.ptr) - @intFromPtr(text.ptr);
                try std.testing.expect(start >= prev_end and start + row.len <= text.len);
                const gap = text[prev_end..start];
                if (i == 0) try std.testing.expectEqual(@as(usize, 0), start);
                // A row break never swallows more than the one space or newline.
                try std.testing.expect(gap.len <= 1);
                try rebuilt.appendSlice(a, gap);
                try rebuilt.appendSlice(a, row);
                prev_end = start + row.len;
            }
            try std.testing.expectEqualStrings(text, rebuilt.items);
        }
    }
}

test "wrapText wraps at word and line boundaries" {
    var lines: [8][]const u8 = undefined;

    // A word ending exactly at the boundary is not broken early.
    try std.testing.expectEqual(@as(usize, 2), wrapText("hello world foo", 11, &lines));
    try std.testing.expectEqualStrings("hello world", lines[0]);
    try std.testing.expectEqualStrings("foo", lines[1]);

    // Existing newlines start a new line (and blank lines are kept).
    try std.testing.expectEqual(@as(usize, 3), wrapText("a\n\nb", 20, &lines));
    try std.testing.expectEqualStrings("a", lines[0]);
    try std.testing.expectEqualStrings("", lines[1]);
    try std.testing.expectEqualStrings("b", lines[2]);

    // A word longer than the width is hard-broken.
    try std.testing.expectEqual(@as(usize, 2), wrapText("abcdefghij", 5, &lines));
    try std.testing.expectEqualStrings("abcde", lines[0]);
    try std.testing.expectEqualStrings("fghij", lines[1]);

    // Text that fits is a single line.
    try std.testing.expectEqual(@as(usize, 1), wrapText("short", 20, &lines));
    try std.testing.expectEqualStrings("short", lines[0]);
}

test "applySgr parses ANSI color codes" {
    const base: vaxis.Style = .{};
    var s = base;

    // Basic foreground color (green).
    applySgr(&s, base, "32");
    try std.testing.expectEqual(@as(u8, 2), s.fg.index);

    // Bold + basic color in one sequence.
    s = base;
    applySgr(&s, base, "1;31");
    try std.testing.expect(s.bold);
    try std.testing.expectEqual(@as(u8, 1), s.fg.index);

    // Code 0 and an empty sequence both reset to the base style.
    s = .{ .bold = true, .fg = .{ .index = 5 } };
    applySgr(&s, base, "0");
    try std.testing.expect(!s.bold);
    try std.testing.expect(std.meta.activeTag(s.fg) == .default);
    s = .{ .italic = true };
    applySgr(&s, base, "");
    try std.testing.expect(!s.italic);

    // 256-color and truecolor extended forms.
    s = base;
    applySgr(&s, base, "38;5;208");
    try std.testing.expectEqual(@as(u8, 208), s.fg.index);
    s = base;
    applySgr(&s, base, "48;2;10;20;30");
    try std.testing.expectEqual([3]u8{ 10, 20, 30 }, s.bg.rgb);

    // Bright foreground maps into the 8-15 palette range.
    s = base;
    applySgr(&s, base, "92");
    try std.testing.expectEqual(@as(u8, 10), s.fg.index);
}

test "author initials: two words -> initials, one word -> first two chars" {
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("AL", authorInitials("Ada Lovelace", &buf));
    try std.testing.expectEqualStrings("AT", authorInitials("Alan Turing", &buf));
    try std.testing.expectEqualStrings("gr", authorInitials("grace", &buf));
    try std.testing.expectEqualStrings("x", authorInitials("x", &buf));
    try std.testing.expectEqualStrings("", authorInitials("", &buf));
    try std.testing.expectEqualStrings("", authorInitials("   ", &buf));
}

test "author colour is a stable per-author indexed colour" {
    const a1 = authorColor("Ada Lovelace");
    const a2 = authorColor("Ada Lovelace");
    const b = authorColor("Alan Turing");
    // Always an indexed (256-colour) value, so it renders on non-truecolor
    // terminals too.
    try std.testing.expect(std.meta.activeTag(a1) == .index);
    // Drawn from the curated palette.
    try std.testing.expect(std.mem.indexOfScalar(u8, &model.author_palette, a1.index) != null);
    // Deterministic: the same author yields the same colour.
    try std.testing.expectEqual(a1.index, a2.index);
    // Different authors (almost always) differ — these two do.
    try std.testing.expect(a1.index != b.index);
}

test "recolorGraphAuthors wraps sentinel authors in their palette colour" {
    const alloc = std.testing.allocator;
    // Two commit lines, each with a 0x1f-wrapped author name.
    const raw = "* abc \x1fAda Lovelace\x1f 2d  subject\n* def \x1fAlan Turing\x1f 3d  other";
    const out = try recolorGraphAuthors(alloc, raw);
    defer alloc.free(out);

    // The sentinels are gone, replaced by SGR spans.
    try std.testing.expect(std.mem.indexOfScalar(u8, out, 0x1f) == null);
    // Each author is wrapped in its own 256-colour code + a default-fg reset.
    var buf: [32]u8 = undefined;
    const ada = try std.fmt.bufPrint(&buf, "\x1b[38;5;{d}mAda Lovelace\x1b[39m", .{authorColorIndex("Ada Lovelace")});
    try std.testing.expect(std.mem.indexOf(u8, out, ada) != null);
    // Surrounding text (graph glyphs, hash, date, subject) is preserved.
    try std.testing.expect(std.mem.indexOf(u8, out, "* abc ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, " 2d  subject\n") != null);
    // Text with no sentinels round-trips unchanged.
    const plain = try recolorGraphAuthors(alloc, "no authors here");
    defer alloc.free(plain);
    try std.testing.expectEqualStrings("no authors here", plain);
}

test "conventionalPrefix parses type/scope/breaking and rejects non-conventional" {
    // type + scope + breaking + ": "
    const a = conventionalPrefix("feat(auth)!: add SSO").?;
    try std.testing.expectEqual(@as(usize, 4), a.type_end); // "feat"
    try std.testing.expectEqual(@as(usize, 10), a.scope_end); // "(auth)"
    try std.testing.expect(a.bang);
    try std.testing.expectEqual(@as(usize, 11), a.colon_start); // ':'
    try std.testing.expectEqual(@as(usize, 13), a.colon_end); // after ": "

    // type + ": " only
    const b = conventionalPrefix("fix: a bug").?;
    try std.testing.expectEqual(@as(usize, 3), b.type_end);
    try std.testing.expectEqual(@as(usize, 3), b.scope_end); // no scope
    try std.testing.expect(!b.bang);

    // scope, no breaking
    const c = conventionalPrefix("docs(readme): tweak").?;
    try std.testing.expectEqual(@as(usize, 4), c.type_end);
    try std.testing.expectEqual(@as(usize, 12), c.scope_end);
    try std.testing.expect(!c.bang);

    // Non-conventional subjects return null.
    try std.testing.expect(conventionalPrefix("just a normal message") == null);
    try std.testing.expect(conventionalPrefix("Merge branch 'x'") == null);
    try std.testing.expect(conventionalPrefix("fix the thing") == null); // no ": "
    try std.testing.expect(conventionalPrefix("feat(unclosed: x") == null); // scope not closed
    try std.testing.expect(conventionalPrefix(": no type") == null);
    try std.testing.expect(conventionalPrefix("") == null);
}

test "buildBannerRow is banner_width columns wide on every row" {
    var buf: [256]u8 = undefined;
    var r: usize = 0;
    while (r < banner_rows) : (r += 1) {
        const row = buildBannerRow(&buf, r);
        // Each codepoint (space or full block) occupies exactly one column.
        try std.testing.expectEqual(@as(usize, banner_width), std.unicode.utf8CountCodepoints(row) catch 0);
    }
}

test "currentYear converts epoch seconds to the calendar year" {
    try std.testing.expectEqual(@as(u16, 2026), currentYear(0)); // fallback
    try std.testing.expectEqual(@as(u16, 2024), currentYear(1_704_067_200)); // 2024-01-01Z
    try std.testing.expectEqual(@as(u16, 2026), currentYear(1_767_225_600)); // 2026-01-01Z
}

test "utf8CellLen consumes whole sequences and rejects bad bytes" {
    // ASCII: one byte.
    try std.testing.expectEqual(@as(?usize, 1), utf8CellLen("a", 0));
    // 2-byte (é = C3 A9), 3-byte (em-dash — = E2 80 94), 4-byte (😀 = F0 9F 98 80).
    try std.testing.expectEqual(@as(?usize, 2), utf8CellLen("é", 0));
    try std.testing.expectEqual(@as(?usize, 3), utf8CellLen("—", 0));
    try std.testing.expectEqual(@as(?usize, 4), utf8CellLen("😀", 0));
    // The em-dash must be read as one unit, not three '?'s.
    try std.testing.expectEqual(@as(?usize, 3), utf8CellLen("a—b", 1));

    // A lone continuation byte and a truncated sequence are rejected (the caller
    // emits one '?' and advances a byte).
    try std.testing.expectEqual(@as(?usize, null), utf8CellLen(&.{0x94}, 0)); // stray continuation
    try std.testing.expectEqual(@as(?usize, null), utf8CellLen(&.{ 0xE2, 0x80 }, 0)); // truncated
}

test "helpKeyEnd isolates the key column of a command line" {
    const keyOf = struct {
        fn f(line: []const u8) ?[]const u8 {
            const end = helpKeyEnd(line) orelse return null;
            return line[2..end];
        }
    }.f;

    // Single keys, synonyms, and chords.
    try std.testing.expectEqualStrings("q, ctrl+c", keyOf("  q, ctrl+c      quit").?);
    try std.testing.expectEqualStrings("ctrl+l", keyOf("  ctrl+l         commit graph viewer").?);
    try std.testing.expectEqualStrings("\\", keyOf("  \\              toggle split view").?);
    try std.testing.expectEqualStrings("space, enter", keyOf("  space, enter   switch into the worktree").?);

    // Headers, continuation lines, and prose notes have no key column.
    try std.testing.expect(keyOf("Global") == null); // header (col 0)
    try std.testing.expect(keyOf("                 continued description here") == null); // deep indent
    try std.testing.expect(keyOf("  a note with only single spaces between words") == null);

    // Every real command line in the table yields a key; every non-empty,
    // non-header line either yields a key or is an indented continuation.
    for (help_lines) |line| {
        if (line.len == 0) continue;
        if (line[0] != ' ') continue; // header
        if (std.mem.startsWith(u8, line, "  ")) {
            // A "  <key>" command line must expose a non-empty key.
            if (helpKeyEnd(line)) |end| try std.testing.expect(end > 2);
        }
    }
}

test "help lines contain searchable, highlightable terms" {
    // The search highlights occurrences of the query across the help text; make
    // sure the terms the UI promises are actually present to find.
    var found_bisect = false;
    var found_stash_header = false;
    for (help_lines) |line| {
        if (textmatch.findSmart(line, "bisect", 0) != null) found_bisect = true;
        if (std.mem.startsWith(u8, line, "Stash")) found_stash_header = true;
    }
    try std.testing.expect(found_bisect);
    try std.testing.expect(found_stash_header);
    // Smart case: a lowercase query finds a capitalised header occurrence.
    try std.testing.expect(textmatch.findSmart("Stash", "stash", 0) != null);
}

test "updateBadgeLabel shortens to the room it has" {
    var buf: [96]u8 = undefined;
    const v: updatecheck_mod.Version = .{ .major = 0, .minor = 78, .patch = 0 };
    try std.testing.expectEqualStrings(" ziggity 0.78.0 available ", updateBadgeLabel(&buf, v, 60).?);
    try std.testing.expectEqualStrings(" ziggity 0.78.0 available ", updateBadgeLabel(&buf, v, 26).?);
    try std.testing.expectEqualStrings(" ziggity 0.78.0 ", updateBadgeLabel(&buf, v, 25).?);
    try std.testing.expectEqualStrings(" ziggity 0.78.0 ", updateBadgeLabel(&buf, v, 16).?);
    try std.testing.expect(updateBadgeLabel(&buf, v, 15) == null);
    try std.testing.expect(updateBadgeLabel(&buf, v, 0) == null);
}
