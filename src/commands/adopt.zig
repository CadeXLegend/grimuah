const std = @import("std");
const config = @import("../config.zig");
const presets = @import("../presets.zig");
const templates = @import("../templates.zig");

/// the two files an adopted project gets, named the way `summon` names them
const config_file = "architecture.config.json";
const schema_file = "architecture.schema.json";

/// the schema `summon` writes, so an adopted project carries the same file
const embedded_schema: []const u8 = @embedFile("../architecture.schema.json");

/// the layers an adopted project starts with
///
/// cosmetic and structural judge the shape the tree already has: the file names,
/// where they sit, and the direction of imports. resilience and behavioural
/// rewrite code, so a tree that has never been gated would report little but
/// those, and they come on once the structural findings are gone
const starting_layers = config.Layers{
    .cosmetic = true,
    .structural = true,
    .resilience = false,
    .behavioural = false,
};

pub fn run(allocator: std.mem.Allocator, io: std.Io, preset_name: ?[]const u8, force: bool) !void {
    const requested: ?presets.Preset = if (preset_name) |name|
        presets.Preset.fromName(name) orelse {
            std.debug.print("adopt: unknown preset '{s}', the presets are default, webapp, cli, backend and bot\n", .{name});
            std.process.exit(1);
        }
    else
        null;

    if (!force and pathExists(io, config_file)) {
        std.debug.print("adopt: {s} already exists, pass --force to rewrite it\n", .{config_file});
        std.process.exit(1);
    }

    const present = try presentPaths(allocator, io);
    const chosen = requested orelse detectPreset(allocator, present) orelse {
        std.debug.print(
            \\adopt: no surface directory from any preset is here
            \\adopt registers a tree that already exists, run grimuah summon to scaffold a new one
            \\
        , .{});
        std.process.exit(1);
    };

    const parsed = presets.loadPreset(allocator, chosen) catch |err| {
        std.debug.print("adopt: could not read preset {s}: {s}\n", .{ @tagName(chosen), @errorName(err) });
        std.process.exit(1);
    };
    const preset = parsed.value;

    const surfaces = try selectSurfaces(allocator, preset.surfaces, present);
    if (surfaces.len == 0) {
        std.debug.print("adopt: none of the directories preset {s} carries are here\n", .{@tagName(chosen)});
        for (preset.surfaces) |surface| std.debug.print("  {s}\n", .{surface.path});
        std.process.exit(1);
    }

    var roots: std.ArrayList([]const u8) = .empty;
    for (preset.sourceRoots) |root| {
        if (contains(present, root)) try roots.append(allocator, root);
    }

    // a shared root that is not on disk is declared off, so the config never
    // names a directory the project does not have
    const root_lib = if (contains(present, preset.rootLib.path))
        preset.rootLib
    else
        config.RootLib{ .enabled = false, .path = preset.rootLib.path };

    const adopted = config.Config{
        .sourceRoots = roots.items,
        .surfaces = surfaces,
        .layers = starting_layers,
        .rootLib = root_lib,
    };

    const json_text = try std.fmt.allocPrint(allocator, "{f}", .{config.Formatter{ .value = &adopted }});
    try templates.writeFile(io, config_file, json_text);
    try templates.writeFile(io, schema_file, embedded_schema);

    const unregistered = try unregisteredPaths(allocator, io, roots.items, surfaces);

    std.debug.print("adopt: preset {s}\n", .{@tagName(chosen)});
    for (surfaces) |surface| {
        const suffix = if (surface.suffixes.len > 0) surface.suffixes[0] else "";
        std.debug.print("  {s:<12} {s:<18} {s:<18} dagOrder {d}\n", .{
            surface.name,
            surface.path,
            suffix,
            surface.dagOrder,
        });
    }
    if (roots.items.len > 0) {
        std.debug.print("sourceRoots: ", .{});
        for (roots.items, 0..) |root, index| {
            if (index > 0) std.debug.print(", ", .{});
            std.debug.print("{s}", .{root});
        }
        std.debug.print("\n", .{});
    }
    std.debug.print("wrote {s} and {s}\n", .{ config_file, schema_file });
    std.debug.print("layers: cosmetic and structural on, resilience and behavioural off\n", .{});
    std.debug.print("resilience and behavioural rewrite code, so turn them on once the structural findings are gone\n", .{});
    if (unregistered.len > 0) {
        std.debug.print("these directories are in no surface, so no import or naming rule covers them:\n", .{});
        for (unregistered) |path| {
            std.debug.print("  grimuah add {s} --path {s}\n", .{ std.fs.path.basename(path), path });
        }
    }
    std.debug.print("next: grimuah check\n", .{});
}

/// every surface path, source root and shared root any preset declares that
/// exists in this project
///
/// the answer is read once and shared by the preset detection, the surface
/// selection and the source roots, so all three agree about the tree
fn presentPaths(allocator: std.mem.Allocator, io: std.Io) ![]const []const u8 {
    var present: std.ArrayList([]const u8) = .empty;
    for (presets.all) |preset| {
        const parsed = presets.loadPreset(allocator, preset) catch continue;
        for (parsed.value.surfaces) |surface| {
            try addIfPresent(allocator, io, &present, surface.path);
        }
        for (parsed.value.sourceRoots) |root| {
            try addIfPresent(allocator, io, &present, root);
        }
        try addIfPresent(allocator, io, &present, parsed.value.rootLib.path);
    }
    return present.items;
}

fn addIfPresent(allocator: std.mem.Allocator, io: std.Io, present: *std.ArrayList([]const u8), path: []const u8) !void {
    if (contains(present.items, path)) return;
    if (!directoryExists(io, path)) return;
    try present.append(allocator, path);
}

/// the preset whose directories this tree holds, or null when it holds none
///
/// a tie goes to the earlier preset, so a tree with utils, services and
/// components is adopted as `default` rather than as `webapp`, whose two extra
/// surfaces would have to be pruned by hand
fn detectPreset(allocator: std.mem.Allocator, present: []const []const u8) ?presets.Preset {
    var best: ?presets.Preset = null;
    var best_score: usize = 0;
    for (presets.all) |candidate| {
        const parsed = presets.loadPreset(allocator, candidate) catch continue;
        var score: usize = 0;
        for (parsed.value.surfaces) |surface| {
            if (contains(present, surface.path)) score += 1;
        }
        if (score > best_score) {
            best = candidate;
            best_score = score;
        }
    }
    return best;
}

/// the preset's surfaces that exist here, with `dagOrder` numbered from zero
///
/// the renumbering is what makes a filtered preset a valid graph: the config
/// rejects a graph whose orders do not run from zero with no gaps
fn selectSurfaces(
    allocator: std.mem.Allocator,
    surfaces: []const config.Surface,
    present: []const []const u8,
) ![]config.Surface {
    var selected: std.ArrayList(config.Surface) = .empty;
    for (surfaces) |surface| {
        if (!contains(present, surface.path)) continue;
        var kept = surface;
        kept.dagOrder = @intCast(selected.items.len);
        try selected.append(allocator, kept);
    }
    return selected.toOwnedSlice(allocator);
}

/// directories under the source roots that no surface covers
///
/// they are reported rather than registered, because a surface carries a suffix
/// and a place in the import graph that only the project can decide
fn unregisteredPaths(
    allocator: std.mem.Allocator,
    io: std.Io,
    roots: []const []const u8,
    surfaces: []const config.Surface,
) ![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    for (roots) |root| {
        var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var iterator = dir.iterate();
        while (try iterator.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            if (entry.name.len == 0 or entry.name[0] == '.') continue;
            if (std.mem.eql(u8, entry.name, "node_modules")) continue;
            const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ root, entry.name });
            var covered = false;
            for (surfaces) |surface| {
                if (std.mem.eql(u8, surface.path, path)) covered = true;
            }
            if (!covered) try found.append(allocator, path);
        }
    }
    std.mem.sort([]const u8, found.items, {}, lessThanString);
    return found.items;
}

fn lessThanString(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}

fn contains(paths: []const []const u8, path: []const u8) bool {
    for (paths) |candidate| {
        if (std.mem.eql(u8, candidate, path)) return true;
    }
    return false;
}

fn pathExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn directoryExists(io: std.Io, path: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

// ── tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "the preset whose directories are all here wins" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const present = [_][]const u8{ "lib", "src", "src/utils", "src/services", "src/components", "src/pages" };
    try testing.expectEqual(presets.Preset.webapp, detectPreset(arena.allocator(), &present).?);
}

test "a tie goes to the earlier preset, so no surface has to be pruned" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const present = [_][]const u8{ "src", "src/utils", "src/services", "src/components" };
    try testing.expectEqual(presets.Preset.default, detectPreset(arena.allocator(), &present).?);
}

test "a tree holding none of the preset directories detects nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const present = [_][]const u8{"docs"};
    try testing.expect(detectPreset(arena.allocator(), &present) == null);
}

test "a filtered preset is numbered from zero with no gap" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const parsed = try presets.loadPreset(allocator, .webapp);
    const present = [_][]const u8{ "src/utils", "src/services", "src/components" };
    const selected = try selectSurfaces(allocator, parsed.value.surfaces, &present);

    try testing.expectEqual(@as(usize, 3), selected.len);
    for (selected, 0..) |surface, index| {
        try testing.expectEqual(@as(u32, @intCast(index)), surface.dagOrder);
    }
    try testing.expectEqualStrings("utils", selected[0].name);
    try testing.expectEqualStrings("components", selected[2].name);
}

test "a preset with no directory on disk selects nothing" {
    const parsed = try presets.loadPreset(testing.allocator, .backend);
    defer parsed.deinit();
    const present = [_][]const u8{"src/pages"};
    const selected = try selectSurfaces(testing.allocator, parsed.value.surfaces, &present);
    defer testing.allocator.free(selected);
    try testing.expectEqual(@as(usize, 0), selected.len);
}
