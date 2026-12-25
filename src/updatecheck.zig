//! Finds out whether a newer ziggity has been released, for the badge on the
//! main panel. It only ever tells the user: installing the new version stays
//! with whatever installed this one.
//!
//! The question is one `git ls-remote` of ziggity's own release tags, asked once
//! per launch when everything else has loaded. It needs nothing beyond git, goes
//! through the proxy git is configured with, and says nothing about the user or
//! their repositories. Offline or blocked means "nothing new to report", never
//! an error on screen.
const std = @import("std");

const Environ = std.process.Environ.Map;
pub const Version = std.SemanticVersion;

/// The version this binary was built as.
pub const running_version: []const u8 = @import("build_options").version;
/// Where the release tags are read from.
pub const repo_url = "https://github.com/simoarpe/ziggity.git";
/// The page that lists the releases and their notes.
pub const releases_url = "https://github.com/simoarpe/ziggity/releases";

/// Give up on a connection that hangs instead of failing.
const lookup_timeout_secs = 30;

/// The highest release tag at `url`, or null when it could not be read. Blocks
/// on the network, so it runs on a worker.
pub fn newestRelease(allocator: std.mem.Allocator, io: std.Io, environ: *const Environ, url: []const u8) ?Version {
    // Point git at no repository: the open one's own config (a proxy, an extra
    // HTTP header, a rewritten URL) is meant for its remotes, not for this.
    var env = environ.clone(allocator) catch return null;
    defer env.deinit();
    env.put("GIT_DIR", "/dev/null") catch return null;

    const result = std.process.run(allocator, io, .{
        // No credential helper: the tags are public, and a background question
        // must never raise a login window.
        .argv = &.{ "git", "-c", "credential.helper=", "ls-remote", "--tags", "--refs", url, "v*" },
        .environ_map = &env,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(lookup_timeout_secs) } },
    }) catch return null;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }
    return highestTag(result.stdout);
}

/// Whether `release` is newer than the version `running`. A development build
/// comes before the release it leads to.
pub fn isNewer(release: Version, running: []const u8) bool {
    const current = Version.parse(running) catch return false;
    return release.order(current) == .gt;
}

/// The highest version in `git ls-remote --tags` output (`<oid>\trefs/tags/v1.2.3`
/// per line), whatever order the tags come in.
fn highestTag(bytes: []const u8) ?Version {
    const prefix = "refs/tags/v";
    var highest: ?Version = null;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        const ref = std.mem.trim(u8, line[tab + 1 ..], " \r");
        if (!std.mem.startsWith(u8, ref, prefix)) continue;
        const version = Version.parse(ref[prefix.len..]) catch continue;
        // A release candidate is not a release to point people at.
        if (version.pre != null or version.build != null) continue;
        if (highest == null or version.order(highest.?) == .gt) highest = version;
    }
    return highest;
}

const testing = std.testing;

fn expectVersion(expected: []const u8, actual: ?Version) !void {
    var buf: [64]u8 = undefined;
    const v = actual orelse return error.NoVersion;
    try testing.expectEqualStrings(expected, try std.fmt.bufPrint(&buf, "{d}.{d}.{d}", .{ v.major, v.minor, v.patch }));
}

test "highestTag compares versions as numbers and skips anything but a plain release" {
    const oid = "1111111111111111111111111111111111111111\t";
    // By name, the order `git ls-remote` gives, so v0.9.0 comes last.
    try expectVersion("0.76.0", highestTag(oid ++ "refs/tags/v0.10.0\n" ++
        oid ++ "refs/tags/v0.76.0\r\n" ++
        oid ++ "refs/tags/v0.77.0-rc1\n" ++
        oid ++ "refs/tags/v0.8.0\n" ++
        oid ++ "refs/tags/v0.9.0\n" ++
        oid ++ "refs/tags/vnext\n" ++
        oid ++ "refs/heads/v9.9.9\n"));
    try testing.expect(highestTag("") == null);
    try testing.expect(highestTag("fatal: unable to access\n") == null);
}

test "isNewer reports only a release above the running version" {
    const release: Version = .{ .major = 0, .minor = 77, .patch = 0 };
    try testing.expect(isNewer(release, "0.76.0"));
    try testing.expect(isNewer(release, "0.9.12"));
    try testing.expect(isNewer(release, "0.77.0-dev"));
    try testing.expect(!isNewer(release, "0.77.0"));
    try testing.expect(!isNewer(release, "0.78.0-dev"));
    try testing.expect(!isNewer(release, "unknown"));
}

test "newestRelease reads the tags, and not the open repository's config (e2e)" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const origin = try std.fs.path.join(a, &.{ root, "origin" });
    defer a.free(origin);
    const missing = try std.fs.path.join(a, &.{ root, "missing" });
    defer a.free(missing);

    var env = try testing.environ.createMap(a);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    // Set when the suite is started from a git hook.
    for ([_][]const u8{ "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE" }) |name| _ = env.swapRemove(name);

    // The open repository sends every path under `root` somewhere else.
    const redirect = try std.fmt.allocPrint(a, "url.{s}.insteadOf", .{missing});
    defer a.free(redirect);
    const setup = [_][]const []const u8{
        &.{ "git", "init", "-q", origin },
        &.{ "git", "-C", origin, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "one" },
        &.{ "git", "-C", origin, "tag", "v0.9.0" },
        &.{ "git", "-C", origin, "tag", "v0.10.0" },
        &.{ "git", "-C", origin, "config", redirect, origin },
    };
    for (setup) |argv| {
        const r = try std.process.run(a, io, .{ .argv = argv, .environ_map = &env });
        defer a.free(r.stdout);
        defer a.free(r.stderr);
        if (r.term != .exited or r.term.exited != 0) return error.SetupFailed;
    }
    const git_dir = try std.fs.path.join(a, &.{ origin, ".git" });
    defer a.free(git_dir);
    try env.put("GIT_DIR", git_dir);

    try expectVersion("0.10.0", newestRelease(a, io, &env, origin));
    try testing.expect(newestRelease(a, io, &env, missing) == null);
}
