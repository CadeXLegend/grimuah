const std = @import("std");

/// the three numeric fields a released version carries
const field_count = 3;

/// the package manifest this binary was built beside
///
/// the release number is written in one place, `package.json`. the release
/// script derives the tag from that field and the release workflow builds the
/// tagged commit, so the number in the manifest and the number on the release
/// are the same one
const manifest = @embedFile("package-json");

/// the version this binary was built from, read out of `package.json`
///
/// the manifest is a fixed file the build embeds, so a missing or malformed
/// field fails the build rather than a run
pub const current = versionIn(manifest) orelse
    @compileError("package.json declares no version field");

/// the string value of the `version` field in a package manifest, or null when
/// the manifest carries no string there
fn versionIn(source: []const u8) ?[]const u8 {
    const key = "\"version\"";
    const key_at = std.mem.indexOf(u8, source, key) orelse return null;
    const after_key = source[key_at + key.len ..];
    const colon_at = std.mem.indexOfScalar(u8, after_key, ':') orelse return null;
    const after_colon = std.mem.trimStart(u8, after_key[colon_at + 1 ..], " \t\r\n");
    if (after_colon.len == 0 or after_colon[0] != '"') return null;
    const value = after_colon[1..];
    const end_at = std.mem.indexOfScalar(u8, value, '"') orelse return null;
    return value[0..end_at];
}

/// the numeric fields of a version or release tag
///
/// a leading `v` and a suffix after `-` are not part of the ordering, so `v0.3.0`
/// and `0.3.0-rc1` both read as `0.3.0`. null means the string names no
/// three-field version, which is the answer a caller treats as "not an upgrade"
fn parseFields(text: []const u8) ?[field_count]u32 {
    const without_prefix = std.mem.trimStart(u8, text, "v");
    const core = if (std.mem.indexOfScalar(u8, without_prefix, '-')) |dash_at|
        without_prefix[0..dash_at]
    else
        without_prefix;

    var fields: [field_count]u32 = @splat(0);
    var parts = std.mem.splitScalar(u8, core, '.');
    var filled: usize = 0;
    while (parts.next()) |part| {
        if (filled == field_count) return null;
        fields[filled] = std.fmt.parseInt(u32, part, 10) catch return null;
        filled += 1;
    }
    if (filled != field_count) return null;
    return fields;
}

/// whether `candidate` names a later version than `current`
///
/// a string that names no version is never later, so a malformed tag cannot
/// start a download
pub fn isNewer(candidate: []const u8, current_version: []const u8) bool {
    const candidate_fields = parseFields(candidate) orelse return false;
    const current_fields = parseFields(current_version) orelse return false;
    for (candidate_fields, current_fields) |candidate_field, current_field| {
        if (candidate_field != current_field) return candidate_field > current_field;
    }
    return false;
}

// ── tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "the version is read out of a manifest that carries other fields" {
    const source =
        \\{
        \\  "name": "grimuah",
        \\  "version": "1.4.2",
        \\  "private": true,
        \\  "scripts": { "test": "node --test" }
        \\}
    ;
    try testing.expectEqualStrings("1.4.2", versionIn(source).?);
}

test "a manifest with no version field reads as null" {
    try testing.expect(versionIn("{\n  \"name\": \"grimuah\"\n}") == null);
    try testing.expect(versionIn("") == null);
}

test "the binary carries a version a release tag could name" {
    // asked as a question about the shape rather than the number: the number
    // moves on every release, and this suite runs before the bump
    try testing.expect(parseFields(current) != null);
}

test "a tag compares without its leading v" {
    try testing.expect(isNewer("v0.3.0", "0.2.0"));
    try testing.expect(!isNewer("v0.2.0", "0.2.0"));
    try testing.expect(!isNewer("v0.1.9", "0.2.0"));
}

test "each field orders on its own weight" {
    try testing.expect(isNewer("0.10.0", "0.9.9"));
    try testing.expect(isNewer("1.0.0", "0.99.99"));
    try testing.expect(isNewer("0.2.10", "0.2.9"));
}

test "a prerelease suffix does not change the ordering" {
    try testing.expectEqual([field_count]u32{ 0, 3, 0 }, parseFields("v0.3.0-rc1").?);
    try testing.expect(!isNewer("0.3.0-rc1", "0.3.0"));
}

test "a string naming no version is never an upgrade" {
    try testing.expect(!isNewer("nightly", "0.2.0"));
    try testing.expect(!isNewer("0.3", "0.2.0"));
    try testing.expect(!isNewer("0.3.0.1", "0.2.0"));
    try testing.expect(!isNewer("0.x.0", "0.2.0"));
    try testing.expect(!isNewer("", "0.2.0"));
}

test "a binary with no readable version reports nothing newer" {
    try testing.expect(!isNewer("v9.9.9", "unknown"));
}
