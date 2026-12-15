const std = @import("std");
const builtin = @import("builtin");
const version = @import("../version.zig");

/// the repository every release is published from
const repository = "CadeXLegend/grimuah";

/// the endpoint that names the newest release, tag included
const latest_release_url = "https://api.github.com/repos/" ++ repository ++ "/releases/latest";

/// where a published asset is served from, with the tag and the asset name left
/// to the caller
const download_root = "https://github.com/" ++ repository ++ "/releases/download/";

/// the asset the release workflow publishes the digests of every binary in
const checksums_asset = "checksums.txt";

/// the platforms the release workflow publishes binaries for, named the way the
/// asset names spell them
const platforms = [_]struct {
    os: std.Target.Os.Tag,
    arch: std.Target.Cpu.Arch,
    name: []const u8,
}{
    .{ .os = .linux, .arch = .x86_64, .name = "linux-x86_64" },
    .{ .os = .macos, .arch = .aarch64, .name = "macos-arm64" },
};

/// the safety profile each published build carries, named the way the asset
/// names spell it
const variants = [_]struct {
    mode: std.builtin.OptimizeMode,
    name: []const u8,
}{
    .{ .mode = .ReleaseSafe, .name = "release-safe" },
    .{ .mode = .ReleaseSmall, .name = "release-small" },
};

/// the downloader every url goes through
///
/// curl rather than an http client inside the binary, because the tls and
/// certificate machinery would add about 770 kb to a release build and `curl` is
/// what `install.sh` already needs to install grimuah in the first place
const downloader = "curl";

/// the program and flags every download starts with
///
/// `-f` makes an http error an exit code rather than a saved error page, and
/// `--proto =https` refuses to downgrade a redirect to plain http. `--` ends the
/// flags, so the url is never read as one
const downloader_command = [_][]const u8{
    downloader,
    "-fsSL",
    "--proto",
    "=https",
    "--tlsv1.2",
    "--connect-timeout",
    connect_timeout_seconds,
    "--max-time",
    transfer_timeout_seconds,
    "--",
};

/// seconds the downloader waits for a connection, so an unreachable network
/// fails instead of hanging the terminal
const connect_timeout_seconds = "15";

/// seconds the downloader allows for a whole transfer, which a one megabyte
/// asset finishes inside on any link that moves at all
const transfer_timeout_seconds = "120";

/// the most a single download may return
///
/// a release asset is around a megabyte, so this is room for a slow but honest
/// transfer and a stop for a server that sends a stream instead
const max_download_bytes: std.Io.Limit = .limited(64 * 1024 * 1024);

/// the most curl's own message may return
const max_message_bytes: std.Io.Limit = .limited(4096);

/// what `grimuah self-update` was asked to do
pub const Options = struct {
    /// report whether a newer release exists rather than installing it
    check_only: bool = false,
    /// install the latest release even when this build is not older than it
    force: bool = false,
};

/// the asset the release workflow publishes for a platform, or null when it
/// publishes none
///
/// the mode is what tells the two builds apart: a release-safe binary replaces
/// itself with release-safe, so the safety checks a user has keep their meaning
fn assetNameFor(
    comptime os: std.Target.Os.Tag,
    comptime arch: std.Target.Cpu.Arch,
    comptime mode: std.builtin.OptimizeMode,
) ?[]const u8 {
    return comptime asset: {
        const platform = platformNameFor(os, arch) orelse break :asset null;
        const variant = variantNameFor(mode) orelse break :asset null;
        break :asset "grimuah-" ++ platform ++ "-" ++ variant;
    };
}

fn platformNameFor(comptime os: std.Target.Os.Tag, comptime arch: std.Target.Cpu.Arch) ?[]const u8 {
    inline for (platforms) |candidate| {
        if (candidate.os == os and candidate.arch == arch) return candidate.name;
    }
    return null;
}

fn variantNameFor(comptime mode: std.builtin.OptimizeMode) ?[]const u8 {
    inline for (variants) |candidate| {
        if (candidate.mode == mode) return candidate.name;
    }
    return null;
}

/// the digest `checksums.txt` states for `asset_name`
///
/// `sha256sum` writes `<digest>  <path>`, and the path is whatever the release
/// workflow passed it, so the last segment is what is compared and either form
/// matches. null means the file names no digest for that asset
fn digestFor(checksums: []const u8, asset_name: []const u8) ?[]const u8 {
    var lines = std.mem.tokenizeScalar(u8, checksums, '\n');
    while (lines.next()) |line| {
        const separator_at = std.mem.indexOfAny(u8, line, " \t") orelse continue;
        const digest = line[0..separator_at];
        const listed_path = std.mem.trimStart(u8, line[separator_at..], " \t");
        if (std.mem.eql(u8, std.fs.path.basename(listed_path), asset_name)) return digest;
    }
    return null;
}

/// the one field of the releases reply this command reads
const ReleaseReply = struct {
    tag_name: []const u8,
};

/// the tag the releases endpoint answered, or null when the body names none
///
/// the body is only read for `tag_name`: every other field is ignored, so a
/// field added to the reply cannot break the reading. the tag lives in
/// `allocator`, which the caller owns
fn tagFromRelease(allocator: std.mem.Allocator, body: []const u8) ?[]const u8 {
    const release = std.json.parseFromSlice(ReleaseReply, allocator, body, .{
        .ignore_unknown_fields = true,
    }) catch return null;
    return release.value.tag_name;
}

/// print why the update stopped and leave with a failure code
///
/// a scripted `grimuah self-update && deploy` has to see that nothing was
/// replaced, so a run that did not update exits non-zero
fn fail(comptime format: []const u8, format_arguments: anytype) noreturn {
    std.debug.print("self-update: " ++ format ++ "\n", format_arguments);
    std.process.exit(1);
}

/// the body of `url`, or null after the reason has been printed
///
/// a redirect is followed, which the asset download needs: github answers a
/// release asset with a redirect to a signed url
fn download(allocator: std.mem.Allocator, io: std.Io, url: []const u8) ?[]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    argv.appendSlice(allocator, &downloader_command) catch fail("out of memory", .{});
    argv.append(allocator, url) catch fail("out of memory", .{});

    const result = std.process.run(allocator, io, .{
        .argv = argv.items,
        .stdout_limit = max_download_bytes,
        .stderr_limit = max_message_bytes,
    }) catch |err| {
        if (err == error.FileNotFound) {
            std.debug.print("self-update: needs curl on PATH to reach github\n", .{});
        } else {
            std.debug.print("self-update: could not run curl: {s}\n", .{@errorName(err)});
        }
        return null;
    };
    if (result.term.success()) return result.stdout;

    const message = std.mem.trim(u8, result.stderr, " \t\r\n");
    if (message.len > 0) {
        std.debug.print("self-update: {s}\n", .{message});
    } else {
        std.debug.print("self-update: curl {t}\n", .{result.term});
    }
    return null;
}

/// the path the running binary is installed at, with symlinks resolved
///
/// a symlinked install replaces the file the link names, because replacing the
/// link itself would leave the old binary reachable through it. it is read
/// before the replacement, because a running process's own path stops naming the
/// file once that file has been renamed away
fn installedPath(io: std.Io, allocator: std.mem.Allocator) ![:0]const u8 {
    const running = try std.process.executablePathAlloc(io, allocator);
    return std.Io.Dir.realPathFileAbsoluteAlloc(io, running, allocator) catch running;
}

/// write `bytes` over the binary at `target_path`
///
/// the bytes land beside the binary first and the rename is what replaces it, so
/// a download that fails halfway leaves the installed binary as it was. on posix
/// the running process keeps the old inode when the rename sweeps it out from
/// under it
fn replaceInstalled(io: std.Io, allocator: std.mem.Allocator, target_path: []const u8, bytes: []const u8) !void {
    const staging_path = try std.fmt.allocPrint(allocator, "{s}.new", .{target_path});
    errdefer std.Io.Dir.deleteFileAbsolute(io, staging_path) catch {};

    var staging = try std.Io.Dir.createFileAbsolute(io, staging_path, .{ .permissions = .executable_file });
    defer staging.close(io);
    try staging.writeStreamingAll(io, bytes);
    try std.Io.Dir.renameAbsolute(staging_path, target_path, io);
}

pub fn run(allocator: std.mem.Allocator, io: std.Io, options: Options) !void {
    const asset = assetNameFor(builtin.os.tag, builtin.cpu.arch, builtin.mode) orelse fail(
        "no published build for {s}-{s} as {s}, the releases carry release-safe and release-small",
        .{ @tagName(builtin.os.tag), @tagName(builtin.cpu.arch), @tagName(builtin.mode) },
    );

    const release_body = download(allocator, io, latest_release_url) orelse std.process.exit(1);
    const tag = tagFromRelease(allocator, release_body) orelse fail("the latest release reply names no tag", .{});

    if (!version.isNewer(tag, version.current) and !options.force) {
        std.debug.print("self-update: {s} is current, the latest release is {s}\n", .{ version.current, tag });
        return;
    }

    if (options.check_only) {
        std.debug.print("self-update: {s} is the latest release, this build is {s}\n", .{ tag, version.current });
        return;
    }

    const checksums_url = try std.fmt.allocPrint(allocator, "{s}{s}/{s}", .{ download_root, tag, checksums_asset });
    const checksums = download(allocator, io, checksums_url) orelse std.process.exit(1);
    const expected_digest = digestFor(checksums, asset) orelse fail("{s} states no digest for {s}", .{ checksums_asset, asset });

    const asset_url = try std.fmt.allocPrint(allocator, "{s}{s}/{s}", .{ download_root, tag, asset });
    const binary = download(allocator, io, asset_url) orelse std.process.exit(1);

    var computed: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(binary, &computed, .{});
    const computed_digest = std.fmt.bytesToHex(computed, .lower);
    if (!std.ascii.eqlIgnoreCase(&computed_digest, expected_digest)) {
        fail("{s} does not match the digest {s} states, nothing written", .{ asset, checksums_asset });
    }

    const target_path = installedPath(io, allocator) catch |err|
        fail("could not tell where this binary is installed: {s}", .{@errorName(err)});
    replaceInstalled(io, allocator, target_path, binary) catch |err| {
        std.debug.print("self-update: could not replace {s}: {s}\n", .{ target_path, @errorName(err) });
        fail("reinstall with install.sh, or run this where the binary is writable", .{});
    };

    std.debug.print("self-update: {s} -> {s}, wrote {s}\n", .{ version.current, tag, target_path });
}

// ── tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "the asset name follows the platform and the build mode" {
    try testing.expectEqualStrings(
        "grimuah-linux-x86_64-release-safe",
        assetNameFor(.linux, .x86_64, .ReleaseSafe).?,
    );
    try testing.expectEqualStrings(
        "grimuah-linux-x86_64-release-small",
        assetNameFor(.linux, .x86_64, .ReleaseSmall).?,
    );
    try testing.expectEqualStrings(
        "grimuah-macos-arm64-release-safe",
        assetNameFor(.macos, .aarch64, .ReleaseSafe).?,
    );
}

test "a platform with no published build names no asset" {
    try testing.expect(assetNameFor(.windows, .x86_64, .ReleaseSafe) == null);
    try testing.expect(assetNameFor(.linux, .aarch64, .ReleaseSafe) == null);
}

test "a debug build names no asset, because the workflow publishes only release builds" {
    try testing.expect(assetNameFor(.linux, .x86_64, .Debug) == null);
}

test "a digest is found beside a bare name and beside a gathered directory" {
    const checksums =
        \\9f2c1a5b4d3e0f7a8b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e1f0a9b8c7d6e5f4a  grimuah-linux-x86_64-release-safe
        \\0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef  grimuah-macos-arm64-release-safe
        \\fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210  artifacts/grimuah-linux-x86_64-release-small
        \\
    ;
    try testing.expectEqualStrings(
        "9f2c1a5b4d3e0f7a8b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e1f0a9b8c7d6e5f4a",
        digestFor(checksums, "grimuah-linux-x86_64-release-safe").?,
    );
    try testing.expectEqualStrings(
        "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210",
        digestFor(checksums, "grimuah-linux-x86_64-release-small").?,
    );
    try testing.expect(digestFor(checksums, "grimuah-windows-x86_64-release-safe") == null);
}

test "a checksums file with no matching line yields no digest" {
    try testing.expect(digestFor("", "grimuah-linux-x86_64-release-safe") == null);
    try testing.expect(digestFor("just a sentence\n", "grimuah-linux-x86_64-release-safe") == null);
}

test "the release reply is read for its tag and its other fields ignored" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const reply_body =
        \\{"url":"https://api.github.com/repos/CadeXLegend/grimuah/releases/7","tag_name":"v0.3.0","draft":false,"assets":[]}
    ;
    try testing.expectEqualStrings("v0.3.0", tagFromRelease(arena.allocator(), reply_body).?);
}

test "a reply that is not a release names no tag" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expect(tagFromRelease(arena.allocator(), "{\"message\":\"Not Found\"}") == null);
    try testing.expect(tagFromRelease(arena.allocator(), "") == null);
}
