const std = @import("std");
const config = @import("../config.zig");
const templates = @import("../templates.zig");

pub fn run(allocator: std.mem.Allocator, io: std.Io, surface_name: []const u8, requested_path: ?[]const u8) !void {
    var parsed = config.load(io, allocator, "architecture.config.json") catch |err| {
        std.debug.print("error: could not load architecture.config.json: {s}\n", .{@errorName(err)});
        return;
    };
    defer parsed.deinit();
    var cfg = parsed.value;

    // check surface doesn't already exist
    if (cfg.getSurface(surface_name) != null) {
        std.debug.print("error: surface '{s}' already exists\n", .{surface_name});
        return;
    }

    std.debug.print("adding surface '{s}'...\n", .{surface_name});

    // determine dagOrder (deepest + 1)
    const new_dag_order: u32 = findDeepestDagOrder(&cfg) + 1;

    // the surface path is explicit. `src/<name>` is the convention for the src/
    // tree, but a standalone program at the project root (a bot entry point, a
    // CLI) is a surface too, and nothing in the model requires src/
    // a trailing slash is trimmed because shell tab-completion adds one, and
    // "gateway/" would not match "gateway/x.ts" on a segment boundary
    const surface_path = if (requested_path) |explicit_path|
        try allocator.dupe(u8, std.mem.trimEnd(u8, explicit_path, "/"))
    else
        try std.fmt.allocPrint(allocator, "src/{s}", .{surface_name});
    defer allocator.free(surface_path);

    // depth is nesting below the project root, matching the presets:
    // "lib" is 0, "src/db" is 1
    const new_depth: u32 = @intCast(std.mem.count(u8, surface_path, "/"));

    // a new surface carries no allowedImports: the DAG already grants every
    // import to a surface with a lower dagOrder, so listing them would be an
    // entry the checker implies and never reads. only a same-dagOrder or a
    // shallow-to-deep grant has to be written down, and that is the user's call

    // determine legal suffixes based on surface name convention
    const suffixes = try suffixesForSurface(allocator, surface_name);
    defer allocator.free(suffixes);

    const innateMembers = [_][]const u8{ ".types.ts", ".config.ts", ".spec.ts", ".regex-patterns.ts" };

    // create the surface directory
    try std.Io.Dir.cwd().createDirPath(io, surface_path);

    // create example file
    const example_name = try std.fmt.allocPrint(allocator, "example{s}", .{suffixes[0]});
    defer allocator.free(example_name);
    var example_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const example_path = try std.fmt.bufPrint(&example_path_buf, "{s}/{s}", .{ surface_path, example_name });
    try templates.writeFile(io, example_path, "// TODO: implement\n");

    try templates.writeExampleSpec(io, allocator, surface_path, suffixes[0], surface_name);

    // regenerate architecture.config.json with new surface
    try rewriteConfig(io, allocator, &cfg, surface_name, surface_path, new_depth, new_dag_order, suffixes, &innateMembers);

    std.debug.print("added surface '{s}' at {s} (dagOrder {d})\n", .{ surface_name, surface_path, new_dag_order });
}

fn findDeepestDagOrder(cfg: *const config.Config) u32 {
    var max: u32 = 0;
    for (cfg.surfaces) |surface| {
        if (surface.dagOrder > max) max = surface.dagOrder;
    }
    return max;
}

fn suffixesForSurface(allocator: std.mem.Allocator, name: []const u8) ![]const []const u8 {
    // heuristic: surface name to standard suffix pattern
    if (std.mem.eql(u8, name, "validators")) return allocator.dupe([]const u8, &.{ ".validator.ts" });
    if (std.mem.eql(u8, name, "guards")) return allocator.dupe([]const u8, &.{ ".guard.ts" });
    if (std.mem.eql(u8, name, "states")) return allocator.dupe([]const u8, &.{ ".state.ts" });
    if (std.mem.eql(u8, name, "repositories")) return allocator.dupe([]const u8, &.{ ".repo.ts" });

    // default: <name>/<name>.ts (strip trailing 's' for singular)
    var singular = name;
    if (singular.len > 0 and singular[singular.len - 1] == 's') {
        singular = singular[0 .. singular.len - 1];
    }
    return try allocator.dupe([]const u8, &.{
        try std.fmt.allocPrint(allocator, ".{s}.ts", .{singular}),
    });
}

/// rewrite architecture.config.json with a new surface appended
fn rewriteConfig(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: *config.Config,
    name: []const u8,
    path: []const u8,
    depth: u32,
    dagOrder: u32,
    suffixes: []const []const u8,
    innateMembers: []const []const u8,
) !void {
    var json_buf: std.ArrayList(u8) = .empty;
    defer json_buf.deinit(allocator);

    // write opening. a declared source root is written first, matching the
    // order the config formatter uses, and is omitted when the project derives
    // it from the surfaces so an older config round-trips unchanged
    try json_buf.appendSlice(allocator, "{");
    if (cfg.sourceRoots.len > 0) {
        try json_buf.appendSlice(allocator, "\n  \"sourceRoots\": [");
        for (cfg.sourceRoots, 0..) |root, root_index| {
            if (root_index > 0) try json_buf.appendSlice(allocator, ", ");
            try json_buf.appendSlice(allocator, try std.fmt.allocPrint(allocator, "\"{s}\"", .{root}));
        }
        try json_buf.appendSlice(allocator, "],");
    }
    try json_buf.appendSlice(allocator, "\n  \"surfaces\": [\n");

    // write existing surfaces
    for (cfg.surfaces, 0..) |surface, i| {
        try writeSurfaceJson(&json_buf, surface, allocator);
        if (i < cfg.surfaces.len - 1) try json_buf.appendSlice(allocator, ",\n");
    }

    // write new surface
    try json_buf.appendSlice(allocator, ",\n");
    try json_buf.appendSlice(allocator, try std.fmt.allocPrint(allocator, "    {{\n      \"name\": \"{s}\",\n      \"path\": \"{s}\",\n      \"depth\": {d},\n      \"dagOrder\": {d},\n      \"suffixes\": [", .{ name, path, depth, dagOrder }));
    for (suffixes, 0..) |suffix, j| {
        try json_buf.appendSlice(allocator, try std.fmt.allocPrint(allocator, "\"{s}\"", .{suffix}));
        if (j < suffixes.len - 1) try json_buf.appendSlice(allocator, ", ");
    }

    try json_buf.appendSlice(allocator, "],\n      \"innateMembers\": [");
    for (innateMembers, 0..) |innate, j| {
        try json_buf.appendSlice(allocator, try std.fmt.allocPrint(allocator, "\"{s}\"", .{innate}));
        if (j < innateMembers.len - 1) try json_buf.appendSlice(allocator, ", ");
    }

    try json_buf.appendSlice(allocator, "],\n      \"allowedImports\": []\n    }\n  ],\n");

    // write layers
    try json_buf.appendSlice(allocator, try std.fmt.allocPrint(allocator,
        \\  "layers": {{
        \\    "cosmetic": {},
        \\    "structural": {},
        \\    "resilience": {},
        \\    "behavioural": {}
        \\  }}
    , .{ cfg.layers.cosmetic, cfg.layers.structural, cfg.layers.resilience, cfg.layers.behavioural }));

    // write the rules the config names on or off, so a rewrite of the file keeps
    // the toggles the user set
    try config.appendRuleToggles(&json_buf, allocator, cfg.rules.entries);

    // write the carve-outs the config declares, so a rewrite keeps them
    try config.appendExemptions(&json_buf, allocator, cfg.exemptions);

    // write rootLib if enabled
    if (cfg.rootLib.enabled) {
        try json_buf.appendSlice(allocator, try std.fmt.allocPrint(allocator,
            \\,
            \\  "rootLib": {{
            \\    "enabled": true,
            \\    "path": "{s}"
            \\  }}
        , .{cfg.rootLib.path}));
    }

    try json_buf.appendSlice(allocator, "\n}\n");

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "architecture.config.json", .data = json_buf.items });
}

fn writeSurfaceJson(buf: *std.ArrayList(u8), surface: config.Surface, allocator: std.mem.Allocator) !void {
    try buf.appendSlice(allocator, try std.fmt.allocPrint(allocator, "    {{\n      \"name\": \"{s}\",\n      \"path\": \"{s}\",\n      \"depth\": {d},\n      \"dagOrder\": {d},\n      \"suffixes\": [", .{ surface.name, surface.path, surface.depth, surface.dagOrder }));
    for (surface.suffixes, 0..) |suffix, j| {
        try buf.appendSlice(allocator, try std.fmt.allocPrint(allocator, "\"{s}\"", .{suffix}));
        if (j < surface.suffixes.len - 1) try buf.appendSlice(allocator, ", ");
    }
    try buf.appendSlice(allocator, "],\n      \"innateMembers\": [");
    for (surface.innateMembers, 0..) |innate, j| {
        try buf.appendSlice(allocator, try std.fmt.allocPrint(allocator, "\"{s}\"", .{innate}));
        if (j < surface.innateMembers.len - 1) try buf.appendSlice(allocator, ", ");
    }
    try buf.appendSlice(allocator, "],\n      \"allowedImports\": [");
    for (surface.allowedImports, 0..) |imp, j| {
        try buf.appendSlice(allocator, try std.fmt.allocPrint(allocator, "\"{s}\"", .{imp}));
        if (j < surface.allowedImports.len - 1) try buf.appendSlice(allocator, ", ");
    }
    try buf.appendSlice(allocator, "]\n    }");
}
