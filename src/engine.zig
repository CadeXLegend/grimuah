const std = @import("std");
const config = @import("config.zig");
const ir = @import("ir.zig");
// `paths_mod` rather than `paths`, which four functions in this file use for a
// local name
const paths_mod = @import("paths.zig");
const ts = @import("lang/ts.zig");
const typemodel = @import("lang/typemodel.zig");
const rules = @import("rules.zig");
const rule_tokens = @import("rules/tokens.zig");
const config_weight = @import("rules/config_weight.zig");
const scope = @import("scope.zig");

/// the lint engine: discovery, the per-file front-end, rule dispatch, findings
///
/// a file is read once. the token stream is always built, because it is the cheap
/// half of the front-end and most rules read it; the tree is built only when an
/// enabled rule declares `syntax = .ir`, because the parse costs more than the
/// tokenise (measured: 1243ms against 734ms for 5000 files)
///
/// `src/lint.zig` is the token-level engine this one was moved out of. it is kept
/// as the differential oracle: `.auto/rule-parity.sh` runs both over the bench
/// repos and fails on any difference in (line, layer, severity, message)
pub const Finding = rules.Finding;
pub const Severity = rules.Severity;

/// one source of a run, for a caller that already holds it
pub const Source = struct {
    path: []const u8,
    content: []const u8,
};

/// what one file contributes to a run: the findings it produced, the return types
/// it declares, and the call sites its rules could not settle on their own
///
/// the engine keeps one per file, in path order, so a worker writes only its own
/// and the merge needs no lock. `project` stays empty unless an enabled rule
/// declared `needs_project`
pub const Contribution = struct {
    /// the file this came from, borrowed from the run's own path list. it is empty
    /// only for a file the run skipped before reading, which contributes nothing
    path: []const u8 = "",
    findings: std.ArrayList(Finding) = .empty,
    project: rules.Project = .{},

    /// free everything, with the allocator the findings and the project were built
    /// on. every field is left empty, because a merge that empties a contribution
    /// as it reports it and a cleanup that frees whatever is left both run
    pub fn deinit(self: *Contribution, allocator: std.mem.Allocator) void {
        for (self.findings.items) |finding| {
            allocator.free(finding.path);
            allocator.free(finding.message);
        }
        self.findings.deinit(allocator);
        self.project.deinit(allocator);
        self.* = .{};
    }
};

/// the most lint threads a run will start. the work is per file and memory-bound,
/// so past the machine's physical core count the workers contend for the same
/// cores instead of adding throughput: 8 was half this box's 14 cores and left
/// 1.30x on the table, while 16 matches them. the ceiling also keeps a check on a
/// 64-core server from starting 64 threads for a few hundred milliseconds of work
const max_lint_workers = 16;

/// below this a repo's whole scan is shorter than the threads cost to start, so
/// the run stays on one core. the front-end costs ~0.4ms per file, so 64 files is
/// ~25ms of work against a few ms of spawning
const parallel_min_files = 64;

/// scan every lintable source file under `project_root` and return the findings
///
/// `hygiene` runs the native equivalent of the built-in ruleset biome used to
/// provide. it is always on now, and it is a parameter only so the corpus tests
/// can isolate the architecture rules
///
/// the front-end is per file and shares nothing, so a repo with work to spread
/// runs it on several cores. every file's findings are collected into its own slot
/// first and merged in walk order afterwards, which is the order a single core
/// produces, so the output does not depend on the machine. the merge is also where
/// a rule that needs the whole project reaches its verdict, because that verdict
/// cannot be reached until the last file has been read
///
/// reads happen on the worker that needs the bytes: `std.Io` is thread-safe, and
/// leaving them on the calling thread made the reads the serial part of the run
pub fn runAll(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: *const config.Config,
    project_root: []const u8,
    hygiene: bool,
) ![]Finding {
    var findings: std.ArrayList(Finding) = .empty;
    errdefer freeFindings(allocator, findings.items);

    const paths = try collectPaths(io, allocator, cfg, project_root);
    defer {
        for (paths) |path| allocator.free(path);
        allocator.free(paths);
    }

    const contributions = try allocator.alloc(Contribution, paths.len);
    defer allocator.free(contributions);
    for (contributions) |*contribution| contribution.* = .{};
    errdefer for (contributions) |*contribution| contribution.deinit(shared_finding_allocator);

    const available_cores = std.Thread.getCpuCount() catch 1;
    const worker_count = @min(available_cores, max_lint_workers);

    var failure: ?anyerror = null;
    if (paths.len < parallel_min_files or worker_count < 2) {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();

        for (paths, 0..) |path, index| {
            // the front-end's memory is this file's and is reused for the next,
            // the way a worker reuses its own
            _ = arena.reset(.retain_capacity);
            const content = readSource(io, arena.allocator(), project_root, path);
            // the word-boundary pre-test can only rule out a file that no live rule's
            // literal occurs in. a hygiene rule matches a declaration, and a declaration
            // can be named anything, so with the hygiene layer on there is no file to
            // skip and the test is not worth the scan
            if (!rules.lintsEveryFile(cfg, hygiene) and !maybeTrigger(content)) continue;

            lintContent(arena.allocator(), shared_finding_allocator, cfg, &contributions[index], path, content, paths, hygiene, .reclaimed) catch |err| {
                failure = err;
                break;
            };
        }
    } else {
        failure = try lintInParallel(io, cfg, contributions, paths, project_root, hygiene, worker_count);
    }

    try mergeRun(allocator, &findings, contributions, cfg, hygiene);
    if (failure) |err| return err;
    return findings.toOwnedSlice(allocator);
}

/// lint a project that is already in memory, as one run
///
/// production reads from disk, and this is the same run over sources a caller
/// holds: a rule that judges a call by how its callee is declared in another file
/// cannot be tested any other way, because its verdict needs two files at once
pub fn runSources(
    allocator: std.mem.Allocator,
    cfg: *const config.Config,
    sources: []const Source,
    hygiene: bool,
) ![]Finding {
    var findings: std.ArrayList(Finding) = .empty;
    errdefer freeFindings(allocator, findings.items);

    const contributions = try allocator.alloc(Contribution, sources.len);
    defer allocator.free(contributions);
    for (contributions) |*contribution| contribution.* = .{};
    errdefer for (contributions) |*contribution| contribution.deinit(shared_finding_allocator);

    // the run's own paths, which the context hands to a rule whose verdict reads
    // the whole run. this is the caller's memory, not the arena's, because the
    // arena is reclaimed per file
    const source_paths = try allocator.alloc([]const u8, sources.len);
    defer allocator.free(source_paths);
    for (sources, 0..) |source, index| source_paths[index] = source.path;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    for (sources, 0..) |source, index| {
        _ = arena.reset(.retain_capacity);
        try lintContent(arena.allocator(), shared_finding_allocator, cfg, &contributions[index], source.path, source.content, source_paths, hygiene, .reclaimed);
    }

    try mergeRun(allocator, &findings, contributions, cfg, hygiene);
    return findings.toOwnedSlice(allocator);
}

pub fn freeFindings(allocator: std.mem.Allocator, findings: []Finding) void {
    for (findings) |finding| {
        allocator.free(finding.path);
        allocator.free(finding.message);
    }
    allocator.free(findings);
}

/// the lint scope is the config's source roots, so the walk prunes every
/// directory that cannot lead to one and never visits build output, agent scratch
/// directories or vendored trees. symlinks are never followed: the bench repos
/// carry node_modules as a symlink and following it would walk the whole install
///
/// the paths come back in walk order, which is what the merge order is built on
fn collectPaths(io: std.Io, allocator: std.mem.Allocator, cfg: *const config.Config, project_root: []const u8) ![][]u8 {
    var paths: std.ArrayList([]u8) = .empty;
    errdefer {
        for (paths.items) |path| allocator.free(path);
        paths.deinit(allocator);
    }

    var dir = std.Io.Dir.cwd().openDir(io, project_root, .{ .iterate = true }) catch return paths.toOwnedSlice(allocator);
    defer dir.close(io);

    try collectDir(io, allocator, cfg, &paths, dir, "", 0);
    return paths.toOwnedSlice(allocator);
}

fn collectDir(
    io: std.Io,
    allocator: std.mem.Allocator,
    cfg: *const config.Config,
    paths: *std.ArrayList([]u8),
    dir: std.Io.Dir,
    rel_prefix: []const u8,
    depth: u32,
) !void {
    if (depth > 32) return;

    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const rel = try std.fmt.bufPrint(&path_buf, "{s}{s}", .{ rel_prefix, entry.name });

        switch (entry.kind) {
            .directory => {
                if (std.mem.eql(u8, entry.name, "node_modules")) continue;
                if (std.mem.eql(u8, entry.name, ".git")) continue;
                if (!cfg.mayContainLintedFile(rel)) continue;

                var child = dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
                defer child.close(io);

                var child_prefix_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const child_prefix = try std.fmt.bufPrint(&child_prefix_buf, "{s}/", .{rel});
                try collectDir(io, allocator, cfg, paths, child, child_prefix, depth + 1);
            },
            .file => {
                if (!isLintableSource(entry.name)) continue;
                if (!cfg.lintsFile(rel)) continue;
                try paths.append(allocator, try allocator.dupe(u8, rel));
            },
            else => {},
        }
    }
}

/// the shared work queue. every index is claimed by exactly one worker, so a
/// result slot and its failure slot need no lock, and the result list itself is
/// built with the thread-safe allocator the merge frees from
const Batch = struct {
    io: std.Io,
    project_root: []const u8,
    cfg: *const config.Config,
    hygiene: bool,
    paths: []const []const u8,
    contributions: []Contribution,
    failures: []?anyerror,
    next: std.atomic.Value(usize),
};

/// the allocator findings are built with, on both sides of the merge: the worker
/// that reports one and the run that hands it to the caller
const shared_finding_allocator = std.heap.smp_allocator;

fn lintWorker(batch: *Batch, arena: *std.heap.ArenaAllocator) void {
    while (true) {
        const index = batch.next.fetchAdd(1, .monotonic);
        if (index >= batch.paths.len) return;

        // the front-end's memory is the worker's own and is reused for the next
        // file; `retain_capacity` keeps the pages so a worker does not re-map a
        // tree-sized allocation per file
        _ = arena.reset(.retain_capacity);

        const content = readSource(batch.io, arena.allocator(), batch.project_root, batch.paths[index]);
        if (lintContent(arena.allocator(), shared_finding_allocator, batch.cfg, &batch.contributions[index], batch.paths[index], content, batch.paths, batch.hygiene, .reclaimed)) |_| {} else |err| {
            batch.failures[index] = err;
        }
    }
}

/// lint the paths across `worker_count` threads, filling each file's contribution,
/// and return the first failure. the merge is the caller's, because it happens
/// after every file has been read either way
fn lintInParallel(
    io: std.Io,
    cfg: *const config.Config,
    contributions: []Contribution,
    paths: []const []const u8,
    project_root: []const u8,
    hygiene: bool,
    worker_count: usize,
) !?anyerror {
    const failures = try shared_finding_allocator.alloc(?anyerror, paths.len);
    defer shared_finding_allocator.free(failures);
    @memset(failures, null);

    var batch = Batch{
        .io = io,
        .project_root = project_root,
        .cfg = cfg,
        .hygiene = hygiene,
        .paths = paths,
        .contributions = contributions,
        .failures = failures,
        .next = .init(0),
    };

    var arenas: [max_lint_workers]std.heap.ArenaAllocator = undefined;
    for (0..worker_count) |worker| arenas[worker] = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer for (0..worker_count) |worker| arenas[worker].deinit();

    var threads: [max_lint_workers]std.Thread = undefined;
    var spawned: usize = 0;
    for (0..worker_count) |worker| {
        threads[worker] = std.Thread.spawn(.{}, lintWorker, .{ &batch, &arenas[worker] }) catch break;
        spawned += 1;
    }
    for (threads[0..spawned]) |thread| thread.join();
    // drains the queue when no thread could start, and any item a partial spawn
    // left behind. worker zero is finished either way, so its arena is free
    lintWorker(&batch, &arenas[0]);

    for (failures) |failure| {
        if (failure) |err| return err;
    }
    return null;
}

/// turn every file's contribution into the run's findings, in walk order
///
/// a file's deferred call sites follow that file's own findings, so the run still
/// reports a file's rows in one place. the rule table puts the project rules last,
/// which is the order those rows would have had if the rule could have decided on
/// its own
///
/// the project's own indexes are built first, because a project rule's verdict
/// needs every file read: the declared return types a call-site rule tests against,
/// and the import graph a graph rule reads. a graph rule's own row is reached in
/// this walk, from the graph the merge built, so it lands beside the file's other
/// rows
fn mergeRun(
    allocator: std.mem.Allocator,
    findings: *std.ArrayList(Finding),
    contributions: []Contribution,
    cfg: *const config.Config,
    hygiene: bool,
) !void {
    var index = try DeclaredReturns.init(allocator, contributions);
    defer index.deinit();

    var graph: ?rules.ProjectIndex = null;
    if (rules.needsProjectIndex(cfg, hygiene)) graph = try buildProjectIndex(allocator, contributions);
    defer if (graph) |*built| built.deinit();

    var fingerprints: ?rules.FingerprintIndex = null;
    // a cost gate rather than a verdict one, like the collection's: building an index no
    // enabled rule reads changes no row
    if (rules.needsFingerprints(cfg, hygiene)) fingerprints = try buildFingerprintIndex(allocator, contributions, rules.needsRenamedBodies(cfg, hygiene));
    defer if (fingerprints) |*built| built.deinit();

    for (contributions, 0..) |*contribution, file| {
        for (contribution.findings.items) |finding| {
            try findings.append(allocator, .{
                .path = try allocator.dupe(u8, finding.path),
                .line = finding.line,
                .message = try allocator.dupe(u8, finding.message),
                .layer = finding.layer,
                .severity = finding.severity,
            });
        }

        try resolveDeferred(allocator, &index, contribution, findings);
        if (graph) |*built| {
            try rules.resolveIndex(allocator, built, file, contribution.path, cfg, hygiene, findings);
        }
        if (fingerprints) |*built| {
            try rules.resolveFingerprints(allocator, built, &contribution.project, contribution.path, cfg, hygiene, findings);
        }
        contribution.deinit(shared_finding_allocator);
    }
}

/// report the call sites one file deferred, now that every declaration is known
fn resolveDeferred(
    allocator: std.mem.Allocator,
    index: *const DeclaredReturns,
    contribution: *const Contribution,
    findings: *std.ArrayList(Finding),
) !void {
    for (contribution.project.deferred.items) |candidate| {
        // a name the project declares nowhere is not judged: the call may be a
        // builtin, a call to this file's own local, or a call through a shape the
        // reader does not model
        const declared = index.declaredTypesOf(candidate.name) orelse continue;

        var every_declaration_passes = true;
        for (declared) |declared_return| {
            if (!candidate.passes(declared_return)) {
                every_declaration_passes = false;
                break;
            }
        }
        if (!every_declaration_passes) continue;

        try findings.append(allocator, .{
            .path = try allocator.dupe(u8, contribution.path),
            .line = candidate.line,
            .message = try allocator.dupe(u8, candidate.message),
            .layer = candidate.layer.name(),
            .severity = candidate.severity,
        });
    }
}

/// every declared return type a run found, keyed by the name it is declared under
///
/// the project rules judge a call by how its callee is declared, and the
/// declaration can sit in any file, so the whole project is read before a verdict
/// is reached. a name declared more than once keeps every declaration, because a
/// call is reported only when all of them agree
///
/// the names and the texts are the index's own copies: a file's declarations are
/// freed as soon as that file's rows are reported, and the index outlives them
const DeclaredReturns = struct {
    arena: std.heap.ArenaAllocator,
    by_name: std.StringHashMapUnmanaged(std.ArrayListUnmanaged([]const u8)) = .empty,

    fn init(allocator: std.mem.Allocator, contributions: []const Contribution) !DeclaredReturns {
        var index = DeclaredReturns{ .arena = std.heap.ArenaAllocator.init(allocator) };
        errdefer index.deinit();

        for (contributions) |contribution| {
            for (contribution.project.declared_returns.items) |declared_return| try index.add(declared_return);
        }
        return index;
    }

    fn deinit(self: *DeclaredReturns) void {
        self.arena.deinit();
    }

    fn add(self: *DeclaredReturns, declared_return: typemodel.DeclaredReturn) !void {
        const arena = self.arena.allocator();
        // a repeated name leaks the second key into the arena, which the run frees
        // as a whole. narrowing that would need a lookup before the insert, and the
        // arena makes it not worth one
        const entry = try self.by_name.getOrPut(arena, try arena.dupe(u8, declared_return.name));
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(arena, try arena.dupe(u8, declared_return.type_text));
    }

    /// the declared return types of one name, or null when no file declares it
    fn declaredTypesOf(self: *const DeclaredReturns, name: []const u8) ?[]const []const u8 {
        const declared = self.by_name.get(name) orelse return null;
        return declared.items;
    }
};

/// every static import statement one file makes, in statement order
///
/// a specifier can name a package, a file outside every source root, or a path the
/// run never read, and only the merge can tell which: the file itself knows only
/// what it wrote, and the run's own path set is not assembled until every file has
/// been read
fn collectImports(
    allocator: std.mem.Allocator,
    module: *const ir.Module,
    imports: *std.ArrayList(rules.ImportEdge),
) !void {
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(allocator);

    var child = module.firstChildOf(module.root);
    while (child) |current| : (child = module.nextSiblingOf(current)) {
        if (module.kindOf(current) != .import_decl) continue;

        names.clearRetainingCapacity();
        var binding = module.firstChildOf(current);
        while (binding) |candidate| : (binding = module.nextSiblingOf(candidate)) {
            if (module.kindOf(candidate) != .identifier) continue;
            if (module.nodeOf(candidate).binding != .named_import_binding) continue;
            try names.append(allocator, try allocator.dupe(u8, module.nodeOf(candidate).name));
        }

        // the specifier points into the file's own memory, which the worker reuses
        // for the next file, so the run keeps its own copy. a statement that wrote no
        // specifier is left out where the specifiers are read, not here
        try imports.append(allocator, .{
            .specifier = try allocator.dupe(u8, module.nodeOf(current).name),
            .line = module.spanOf(current).line,
            .names = try names.toOwnedSlice(allocator),
        });
    }
}

/// every name one file's code spells, once each
///
/// a rule that asks who else knows a name reads the run's count of the files that
/// spell it, and the keywords the file is written with are not names. the map holds
/// its own copy of each name: the token stream dies with the file, and the index
/// that reads this outlives it
fn collectMentions(
    allocator: std.mem.Allocator,
    tokens: []const ts.Token,
    mentions: *std.StringHashMapUnmanaged(void),
) !void {
    for (tokens) |token| {
        if (token.kind != .word) continue;
        if (ts.isNonReference(token.text)) continue;
        const entry = try mentions.getOrPut(allocator, token.text);
        // the borrowed key becomes this file's own copy. the hash was taken from the
        // same bytes, so lookups still find it, and the copy is what survives the
        // token stream. the guard is an allocation guard rather than a verdict one:
        // a name a file writes fifty times costs one copy instead of fifty, and a
        // mutation that drops it changes no row
        if (!entry.found_existing) entry.key_ptr.* = try allocator.dupe(u8, token.text);
    }
}

/// how many distinct files of the run spell each name
///
/// this is the answer to "who else knows this name": the declaring file spells its
/// own declaration's name, so a count of one is a name nothing outside its module
/// has ever read. the names are the index's own copies, because a file's mentions
/// are freed as soon as its rows are reported
fn countMentionFiles(
    allocator: std.mem.Allocator,
    contributions: []const Contribution,
) !std.StringHashMapUnmanaged(u32) {
    var counts: std.StringHashMapUnmanaged(u32) = .empty;
    for (contributions) |contribution| {
        var names = contribution.project.mentions.keyIterator();
        while (names.next()) |name| {
            const entry = try counts.getOrPut(allocator, name.*);
            if (!entry.found_existing) {
                // the map keeps its own copy, and this is a lifetime guard rather than a
                // tidiness one: the merge frees a file's mentions as soon as its rows are
                // reported, while the graph answers for every file after it
                entry.key_ptr.* = try allocator.dupe(u8, name.*);
                entry.value_ptr.* = 0;
            }
            entry.value_ptr.* += 1;
        }
    }
    return counts;
}

/// every function body one file offers to the run's fingerprint index, in the order the
/// declarations appear, which is the order their rows are reported in
/// the shapes are the detector's own two, and only its two: a named function declaration,
/// and a variable declarator whose initializer is an arrow or a function expression the
/// tree reaches a class member as a function declaration under its class and an object
/// literal's method as a function expression, so neither is a site here, which is what the
/// detector's `ts.isFunctionDeclaration` and `ts.isVariableDeclaration` do not match either
fn collectBodyFingerprints(
    allocator: std.mem.Allocator,
    module: *const ir.Module,
    tokens: []const ts.Token,
    walk: []const ir.WalkEntry,
    bodies: *std.ArrayList(rules.BodyFingerprint),
) !void {
    for (walk) |entry| {
        switch (entry.kind) {
            .function_decl => {
                // a class method arrives as a function declaration under its class, and it
                // carries no name: the front-end consumes the member's own name before it
                // builds the node the empty-name test below is therefore what keeps a
                // method out, and a front-end that starts naming members has to bring this
                // exclusion back with it
                const name = module.nodeOf(entry.index).name;
                if (name.len == 0) continue;
                const body = module.bodyOf(entry.index) orelse continue;
                try appendBodyFingerprint(allocator, module, tokens, name, body, bodies);
            },
            .variable_decl => try appendDeclaratorBodies(allocator, module, tokens, entry.index, bodies),
            else => {},
        }
    }
}

/// the fingerprint of every declarator a `const`, `let` or `var` statement declares whose
/// initializer is a function
/// one declarator is one direct identifier child, which is what keeps a destructuring
/// pattern's names out: they hang off the pattern rather than the statement
/// the initializer
/// is the sibling that follows the name, and a following declarator's own name is not one,
/// so the two never take each other's place
/// the identifier test is the detector's own `ts.isIdentifier(node.name)`, which is what
/// leaves a destructuring declarator whose value is a function to the renamed-copy rule's
/// index instead
///
/// a binding test beside it would be dead: the front-end builds a direct
/// identifier child of a declarator with no binding but a declaration's own
fn appendDeclaratorBodies(
    allocator: std.mem.Allocator,
    module: *const ir.Module,
    tokens: []const ts.Token,
    declaration: ir.NodeIndex,
    bodies: *std.ArrayList(rules.BodyFingerprint),
) !void {
    var child = module.firstChildOf(declaration);
    while (child) |current| : (child = module.nextSiblingOf(current)) {
        const declarator = module.nodeOf(current);
        if (declarator.kind != .identifier) continue;

        const initializer = module.nextSiblingOf(current) orelse continue;
        // the detector's `isArrowFunction || isFunctionExpression`, and `bodyOf` would
        // reject every other kind anyway: widening this test changes no row, so it is the
        // detector's shape restated rather than a verdict guard
        switch (module.kindOf(initializer)) {
            .arrow, .function_expr => {},
            else => continue,
        }
        const body = module.bodyOf(initializer) orelse continue;
        try appendBodyFingerprint(allocator, module, tokens, declarator.name, body, bodies);
    }
}

/// the fingerprint one declaration offers: its name, the body text collapsed beside it, and
/// the line the body starts on, which is where the detector reports
/// the detector's gate is on the COLLAPSED text, so a short body is skipped after the
/// collapse rather than before
/// a raw text under the gate is skipped here anyway, and that
/// test changes nothing: collapsing and trimming only ever shorten a text, and a byte is
/// never fewer than the UTF-16 unit it encodes
fn appendBodyFingerprint(
    allocator: std.mem.Allocator,
    module: *const ir.Module,
    tokens: []const ts.Token,
    name: []const u8,
    body: ir.NodeIndex,
    bodies: *std.ArrayList(rules.BodyFingerprint),
) !void {
    // the body's text and its line both come from the leftmost token it covers rather than
    // from its own span: a body that is a chain of members and calls is one expression to
    // the detector, and its outermost node begins at the chain's tail
    const start = module.expressionStart(body);
    const span = module.spanOf(body);
    const raw = module.source[start..span.end];
    // a cost guard rather than a verdict one: the gate that decides is the collapsed length
    // in `fingerprintKey`, and a raw text under it in bytes cannot clear that, because
    // collapsing and trimming only ever shorten a text, so dropping this test changes no
    // row and allocates a key for every short body
    if (raw.len < rules.minimum_body_length) return;
    const key = (try fingerprintKey(allocator, name, raw)) orelse return;
    errdefer allocator.free(key);
    try bodies.append(allocator, .{
        .name = key[0..name.len],
        .key = key,
        .line = tokens[typemodel.tokenAtOrAfter(tokens, @intCast(start))].line,
        .body = body,
        // the walk starts at the body itself, so the innermost collected body that is a
        // STRICT ancestor of this one is what comes back, which is what a nested declaration
        // needs: a body is not inside itself
        .enclosing_body = enclosingBodyKey(module, bodies.items, body),
    });
}

/// every computation expression one file offers to the run's computation index, in the order
/// the expressions appear, which is the order their rows are reported in
///
/// the walk is the detector's own, and both of its halves matter: only a call, a construction
/// and a template are asked about, and a counted expression is not descended into, because a
/// sub-expression of a counted expression is not a site. the second half is what makes the
/// walk affordable as well: a site's count is a sum over its whole subtree, so asking it of
/// every nested expression would sum the same nodes once per nesting level
///
/// a construction is a `.call` under a `new` unary rather than a node of its own, while the
/// detector's `ts.isCallExpression` excludes a `NewExpression`, so the unary is the site and
/// its count is the `NewExpression`'s. a call inside such a unary needs no test of its own:
/// the unary is visited first, a counted one ends the walk above it, and an uncounted one
/// carries the call's own count, so the call could never clear the gate
fn collectComputationSites(
    allocator: std.mem.Allocator,
    module: *const ir.Module,
    tokens: []const ts.Token,
    rel_path: []const u8,
    bodies: []const rules.BodyFingerprint,
    sites: *std.ArrayList(rules.ComputationSite),
) !void {
    // a smoke module is out of scope twice over: the detector skips one when it builds the
    // run's index and again when it produces rows, so excluding it here covers both, because
    // the sites a file contributes are its own rows and the run's count alike
    if (std.mem.endsWith(u8, rel_path, rules.smoke_module_suffix)) return;
    try appendComputationSites(allocator, module, tokens, bodies, module.root, sites);
}

fn appendComputationSites(
    allocator: std.mem.Allocator,
    module: *const ir.Module,
    tokens: []const ts.Token,
    bodies: []const rules.BodyFingerprint,
    index: ir.NodeIndex,
    sites: *std.ArrayList(rules.ComputationSite),
) !void {
    if (computationCount(module, index)) |count| {
        if (count >= rules.minimum_computation_nodes) {
            try appendComputationSite(allocator, module, tokens, bodies, index, sites);
            return;
        }
    }

    var child = module.firstChildOf(index);
    while (child) |current| : (child = module.nextSiblingOf(current)) {
        try appendComputationSites(allocator, module, tokens, bodies, current, sites);
    }
}

/// the TypeScript descendants of `index` when it is one of the detector's three computation
/// shapes, and null for every other kind
/// a template with no substitution is a `NoSubstitutionTemplateLiteral` rather than a
/// `TemplateExpression`, and it has no children, so the gate is what keeps it out: a test of
/// its own would be one no mutation can catch
fn computationCount(module: *const ir.Module, index: ir.NodeIndex) ?u32 {
    return switch (module.kindOf(index)) {
        .call, .template => module.descendantsOf(index),
        .unary => if (std.mem.eql(u8, module.nodeOf(index).operator, "new")) module.descendantsOf(index) else null,
        else => null,
    };
}

/// the site one counted expression offers: its own collapsed text, the line its leftmost
/// token sits on, and the body the file collects around it
///
/// the text and the line both come from the expression's own start rather than from the
/// node's span, which is what the detector reads: a chain's node begins at the token before
/// its `(` while the expression begins at the value the chain hangs off
fn appendComputationSite(
    allocator: std.mem.Allocator,
    module: *const ir.Module,
    tokens: []const ts.Token,
    bodies: []const rules.BodyFingerprint,
    index: ir.NodeIndex,
    sites: *std.ArrayList(rules.ComputationSite),
) !void {
    const start = module.expressionStart(index);
    const raw = module.expressionText(index);
    const key = try allocator.alloc(u8, raw.len);
    errdefer allocator.free(key);
    const collapsed = collapseWhitespace(key, raw);
    try sites.append(allocator, .{
        .key = try allocator.realloc(key, collapsed.len),
        .line = tokens[typemodel.tokenAtOrAfter(tokens, @intCast(start))].line,
        .enclosing_body = enclosingBodyKey(module, bodies, index),
        .node = index,
    });
}

/// the key of the innermost body of `bodies` around `index`, or null when none of them
/// encloses it
///
/// the walk starts at the site's PARENT, which is what makes it strict: a site that is an
/// arrow's own expression body is not inside that body, and the detector does not suppress
/// that shape either. only a body the file actually collects is a match, so a class method's
/// body is transparent here exactly as it is to the detector, which collects no method
fn enclosingBodyKey(module: *const ir.Module, bodies: []const rules.BodyFingerprint, index: ir.NodeIndex) ?[]const u8 {
    var current = module.parentOf(index);
    while (current) |ancestor| {
        for (bodies) |fingerprint| {
            if (fingerprint.body == ancestor) return fingerprint.key;
        }
        current = module.parentOf(ancestor);
    }
    return null;
}

/// `name|collapsed body text`, allocated at the length the run keeps, or null when the
/// collapsed text is under the detector's gate
/// the key is built at its longest possible size and handed back to the allocator at the
/// length it uses, because a `free` needs the slice the allocation returned
fn fingerprintKey(allocator: std.mem.Allocator, name: []const u8, raw: []const u8) !?[]u8 {
    const separator_length = rules.body_key_separator_length;
    const buffer = try allocator.alloc(u8, name.len + separator_length + raw.len);
    errdefer allocator.free(buffer);

    @memcpy(buffer[0..name.len], name);
    buffer[name.len] = '|';
    const collapsed = collapseWhitespace(buffer[name.len + separator_length ..], raw);
    if (collapsed.units < rules.minimum_body_length) {
        allocator.free(buffer);
        return null;
    }
    return try allocator.realloc(buffer, name.len + separator_length + collapsed.len);
}

/// a collapsed text's byte length and its length in UTF-16 code units, which is what a
/// JavaScript string's own `length` counts
const Collapsed = struct {
    len: usize,
    units: usize,
};

/// `text` with every run of whitespace replaced by one space and both ends trimmed, which
/// is what `text.replace(/\s+/g, " ").trim()` produces
///
/// `destination` holds `text.len`
/// bytes, which the collapse never grows past
/// the count is of UTF-16 code units rather than bytes or code points, because the detector
/// measures a JavaScript string: an astral character counts twice there, and a body holding
/// one would otherwise sit a unit apart from the detector across the gate
///
/// the reader and the unit count are the front-end's, which is where the other reading of a
/// literal's length lives: one formula for how a JavaScript string counts a code point, and
/// one reader that holds a surrogate the way that reading needs it held
fn collapseWhitespace(destination: []u8, text: []const u8) Collapsed {
    var written: usize = 0;
    var units: usize = 0;
    var pending_space = false;
    var index: usize = 0;
    while (index < text.len) {
        const decoded = ts.decodeCodepoint(text, index);
        if (rule_tokens.isJavaScriptSpace(decoded.codepoint)) {
            pending_space = true;
            index += decoded.width;
            continue;
        }
        // a run at either end contributes no space, which is the trim's half of the
        // replacement
        if (pending_space and written > 0) {
            destination[written] = ' ';
            written += 1;
            units += ts.utf16Units(' ');
        }
        pending_space = false;
        @memcpy(destination[written..][0..decoded.width], text[index..][0..decoded.width]);
        written += decoded.width;
        units += ts.utf16Units(decoded.codepoint);
        index += decoded.width;
    }
    return .{ .len = written, .units = units };
}

/// how many distinct files of the run declare each function body
/// the count is of files rather than declarations, which is the detector's own test: one
/// file that writes the same body twice holds one copy of the defect
/// the last-file guard is
/// what keeps the count honest without a per-file set, because the run walks one file's
/// bodies at a time, so a repeat is always a key this file already counted
/// the keys are the index's own copies, because a file's fingerprints are freed as soon as
/// its rows are reported, while the index answers for every file after it
fn countBodyFingerprintFiles(
    allocator: std.mem.Allocator,
    contributions: []const Contribution,
) !std.StringHashMapUnmanaged(rules.FingerprintFiles) {
    var counts: std.StringHashMapUnmanaged(rules.FingerprintFiles) = .empty;
    for (contributions, 0..) |contribution, file| {
        const current: u32 = @intCast(file);
        for (contribution.project.body_fingerprints.items) |fingerprint| {
            const entry = try counts.getOrPut(allocator, fingerprint.key);
            if (!entry.found_existing) {
                // the map keeps its own copy, and this is a lifetime guard rather than a
                // tidiness one: the merge frees a file's fingerprints once its rows are
                // reported, while the index answers for every file after it
                entry.key_ptr.* = try allocator.dupe(u8, fingerprint.key);
                entry.value_ptr.* = .{};
            }
            if (entry.value_ptr.last_file == current) continue;
            entry.value_ptr.last_file = current;
            entry.value_ptr.files += 1;
        }
    }
    return counts;
}

/// how many distinct files of the run write each computation
/// the count is of files rather than sites, which is the detector's own test
/// (`entry.files.size >= 2`), so one file that writes the same expression twice holds one
/// copy of the defect, which makes the per-file guard a verdict guard rather than a
/// tidiness one
/// the keys are the index's own copies, because a file's sites are freed as soon as its rows
/// are reported while the index answers for every file after it
fn countComputationFiles(
    allocator: std.mem.Allocator,
    contributions: []const Contribution,
) !std.StringHashMapUnmanaged(rules.FingerprintFiles) {
    var counts: std.StringHashMapUnmanaged(rules.FingerprintFiles) = .empty;
    for (contributions, 0..) |contribution, file| {
        const current: u32 = @intCast(file);
        for (contribution.project.computation_sites.items) |site| {
            const entry = try counts.getOrPut(allocator, site.key);
            if (!entry.found_existing) {
                entry.key_ptr.* = try allocator.dupe(u8, site.key);
                entry.value_ptr.* = .{};
            }
            if (entry.value_ptr.last_file == current) continue;
            entry.value_ptr.last_file = current;
            entry.value_ptr.files += 1;
        }
    }
    return counts;
}

/// every statement literal one file offers to the run's statement index, in the order the
/// literals appear, which is the order the rows are reported in
///
/// the site comes off the TOKEN stream rather than out of the tree, because a tree walk
/// can only be a subset: the front-end models `interface`, `type`, `enum`, `namespace` and
/// `declare` as one childless node, so a literal-union member never reaches the tree, and a
/// lost site can drop a group below its threshold and lose the whole group
///
/// the shape is the detector's own `ts.isStringLiteral` rather than `StringLiteralLike`,
/// so a backtick literal with no substitution is no site, and the value is the COOKED text,
/// because the detector reads `node.text`: `"It's."` and `'It\'s.'` are one statement, and a
/// `\n` escape folds the way the newline it stands for does
fn collectStatementSites(
    allocator: std.mem.Allocator,
    tokens: []const ts.Token,
    sites: *std.ArrayList(rules.StatementSite),
) !void {
    for (tokens) |token| {
        if (token.kind != .string) continue;

        // the cooked value is never longer than the raw text, so one buffer holds it
        const buffer = try allocator.alloc(u8, token.text.len);
        defer allocator.free(buffer);
        const cooked = ts.decodeStringLiteral(buffer, token.text);
        const value = buffer[0..cooked.len];
        if (!startsStatementText(value)) continue;

        // the collapse never grows the text either, so the key is built at the cooked
        // length and handed back at the length it uses, because a `free` needs the slice
        // the allocation returned
        const key = try allocator.alloc(u8, value.len);
        errdefer allocator.free(key);
        const collapsed = collapseWhitespace(key, value);
        try sites.append(allocator, .{
            .key = try allocator.realloc(key, collapsed.len),
            .line = token.line,
        });
    }
}

/// the statement keywords a duplicate-statement site opens with, which is the detector's
/// own list
const statement_keywords = [_][]const u8{ "select", "insert", "update", "delete", "with", "replace" };

/// whether a cooked literal is a statement, which is the detector's own
/// `/^\s*(SELECT|INSERT|UPDATE|DELETE|WITH|REPLACE)\b/i`
///
/// the leading `\s*` is JavaScript's whitespace set rather than the ASCII one, and the
/// trailing `\b` is the boundary between a word character and anything else, so
/// `SELECTED` opens with the keyword and is still no statement, and the case is ignored
/// the way the detector's `i` flag ignores it
fn startsStatementText(cooked: []const u8) bool {
    var index: usize = 0;
    while (index < cooked.len) {
        const decoded = ts.decodeCodepoint(cooked, index);
        if (!rule_tokens.isJavaScriptSpace(decoded.codepoint)) break;
        index += decoded.width;
    }

    const rest = cooked[index..];
    for (statement_keywords) |keyword| {
        if (rest.len < keyword.len) continue;
        if (!std.ascii.eqlIgnoreCase(rest[0..keyword.len], keyword)) continue;
        // `\b` is the boundary between a word character and anything else, and the end of
        // the text is a boundary too
        // the byte is read through a bound rather than after an
        // early return, so the read cannot leave the slice
        const boundary = if (rest.len > keyword.len) rest[keyword.len] else 0;
        if (!isIdentifierContinue(boundary)) return true;
    }
    return false;
}

/// how many times the run writes each statement
///
/// the count is of OCCURRENCES rather than distinct files, which is the detector's own
/// test, so unlike a body's count there is no per-file dedup to make: two copies in one
/// file are two copies
/// the keys are the index's own copies, because a file's
/// sites are freed as soon as its rows are reported, while the index answers for every
/// file after it
/// that copy is a verdict guard rather than a tidiness one: without it the map compares
/// against a freed slice, and the second file's own copy of a statement loses its row
fn countStatementOccurrences(
    allocator: std.mem.Allocator,
    contributions: []const Contribution,
) !std.StringHashMapUnmanaged(u32) {
    var counts: std.StringHashMapUnmanaged(u32) = .empty;
    for (contributions) |contribution| {
        for (contribution.project.statement_sites.items) |site| {
            const entry = try counts.getOrPut(allocator, site.key);
            if (!entry.found_existing) {
                entry.key_ptr.* = try allocator.dupe(u8, site.key);
                entry.value_ptr.* = 0;
            }
            entry.value_ptr.* += 1;
        }
    }
    return counts;
}

/// how many distinct files of the run write each user-facing sentence
/// the count is of files rather than occurrences, which is the detector's own test: one
/// file that writes the same sentence twice holds one copy of the defect
/// the last-file
/// guard is the same one the body family needs, for the same reason
fn countCopyFiles(
    allocator: std.mem.Allocator,
    contributions: []const Contribution,
) !std.StringHashMapUnmanaged(rules.FingerprintFiles) {
    var counts: std.StringHashMapUnmanaged(rules.FingerprintFiles) = .empty;
    for (contributions, 0..) |contribution, file| {
        const current: u32 = @intCast(file);
        for (contribution.project.copy_sites.items) |site| {
            const entry = try counts.getOrPut(allocator, site.key);
            if (!entry.found_existing) {
                // a lifetime guard rather than a tidiness one: the merge frees a file's
                // sites once its rows are reported, while the index answers for every file
                // after it
                entry.key_ptr.* = try allocator.dupe(u8, site.key);
                entry.value_ptr.* = .{};
            }
            if (entry.value_ptr.last_file == current) continue;
            entry.value_ptr.last_file = current;
            entry.value_ptr.files += 1;
        }
    }
    return counts;
}

/// every user-facing copy literal one file offers to the run's copy index, in the order the
/// literals appear
///
/// the site is the detector's `ts.isStringLiteralLike`: a quoted literal, or a template with
/// no substitution. the gate is the detector's own, a JavaScript string of 24 UTF-16 code
/// units or more that holds two letters around a space, so a key, an id and a short label
/// never count
///
/// the key is the COOKED text with nothing folded, because the detector keys on `node.text`
/// itself: two copies that differ only in the whitespace they are written with are two
/// sentences
///
/// a `.d.ts` contributes here and is skipped at report time, which is the detector's own
/// shape: it walks every file for the owner index and returns early from `detect`
fn collectCopySites(
    allocator: std.mem.Allocator,
    tokens: []const ts.Token,
    source: []const u8,
    sites: *std.ArrayList(rules.CopySite),
) !void {
    var index: usize = 0;
    while (index < tokens.len) {
        const line = tokens[index].line;
        const raw = rule_tokens.literalSite(tokens, source, index) orelse {
            index += 1;
            continue;
        };
        index += 1;

        // the cooked value is never longer than the raw text, so one buffer holds it
        const buffer = try allocator.alloc(u8, raw.len);
        defer allocator.free(buffer);
        const cooked = ts.decodeStringLiteral(buffer, raw);
        if (cooked.units < rules.minimum_duplicated_copy_length) continue;
        const value = buffer[0..cooked.len];
        if (!rule_tokens.hasLettersAroundSpace(value)) continue;

        try sites.append(allocator, .{ .key = try allocator.dupe(u8, value), .line = line });
    }
}

/// String values declared by enums and named const objects in a `.config.ts`.
///
/// the values come off the TOKEN stream because the front-end models `enum` as a childless
/// declaration: it keeps the keyword and the name and builds no member. the walk IS the
/// detector's own `forEachChild` recursion in that respect: it finds the keyword wherever it
/// stands, including inside a `declare module` block, and a member is read only when a
/// top-level `=` is followed by a literal
///
/// the reader's limits are the detector's: a member whose value is an expression
/// (`A = "a" + "b"`), one whose name is computed, and one with no initializer are all shapes
/// the detector collects nothing from, and none of them appeared in the corpus the two
/// readers were compared over
/// one shape the detector REPORTS and this reader used to lose is a member separated from
/// the previous one by a `;`: TypeScript flags that as a parse error and recovers from it
/// with both members intact, so `node.members` holds both while a comma-only split held one,
/// and the SECOND member's value went unreported. measured against the real detector over a
/// two-member enum written that way: three rows from the detector against two from here
fn collectConfigEnumValues(
    allocator: std.mem.Allocator,
    tokens: []const ts.Token,
    source: []const u8,
    module: *const ir.Module,
    values: *std.ArrayList(rules.ConfigEnumValue),
) !void {
    var objects = config_weight.ConstantObjects{ .module = module, .tokens = tokens, .source = source };
    var next_object = objects.next();
    for (tokens, 0..) |token, index| {
        if (next_object) |object| {
            if (object.name == index) {
                try appendConfigConstantValues(allocator, tokens, source, object, values);
                next_object = objects.next();
            }
        }
        if (token.kind != .word or !token.isWord("enum")) continue;

        const name_index = index + 1;
        if (name_index + 1 >= tokens.len or tokens[name_index].kind != .word) continue;
        const enum_name = tokens[name_index].text;
        const open = name_index + 1;
        if (!tokens[open].isPunct("{")) continue;
        const close = rule_tokens.matchingBracket(tokens, open) orelse continue;

        var member_start = open + 1;
        // a comma inside the member's own parentheses, brackets or braces is not a boundary:
        // `A = pick("x", B = "y")` is ONE member to TypeScript, whose initializer is a call the
        // detector collects nothing from, while a split at the nested comma would read
        // `B = "y"` as a member of its own and report a value no member declares
        var depth: usize = 0;
        var cursor = open + 1;
        while (cursor < close) : (cursor += 1) {
            const current = tokens[cursor];
            if (current.kind != .punct) continue;
            const text = current.text;
            if (std.mem.eql(u8, text, "(") or std.mem.eql(u8, text, "[") or std.mem.eql(u8, text, "{")) depth += 1;
            if (std.mem.eql(u8, text, ")") or std.mem.eql(u8, text, "]") or std.mem.eql(u8, text, "}")) depth -= 1;
            if (!isEnumMemberSeparator(text) or depth != 0) continue;
            try appendConfigValue(allocator, tokens, source, enum_name, member_start, cursor, values);
            member_start = cursor + 1;
        }
        try appendConfigValue(allocator, tokens, source, enum_name, member_start, close, values);
    }
}

fn appendConfigConstantValues(
    allocator: std.mem.Allocator,
    tokens: []const ts.Token,
    source: []const u8,
    object: config_weight.ConstantObject,
    values: *std.ArrayList(rules.ConfigEnumValue),
) !void {
    var member_start = object.open + 1;
    while (member_start < object.close) {
        const member = config_weight.constantMember(tokens, source, member_start, object.close).?;
        if (rule_tokens.literalSite(tokens, source, member.value)) |raw| {
            const buffer = try allocator.alloc(u8, raw.len);
            defer allocator.free(buffer);
            const cooked = ts.decodeStringLiteral(buffer, raw);
            const key = tokens[member.key];
            const key_buffer = try allocator.alloc(u8, key.text.len);
            defer allocator.free(key_buffer);
            const name = if (key.kind == .string)
                key_buffer[0..ts.decodeStringLiteral(key_buffer, key.text).len]
            else
                key.text;
            const owner = if (isReferenceIdentifier(name))
                try std.fmt.allocPrint(allocator, "{s}.{s}", .{ tokens[object.name].text, name })
            else
                try std.fmt.allocPrint(allocator, "{s}[{s}]", .{ tokens[object.name].text, key.text });
            errdefer allocator.free(owner);
            const value = try allocator.dupe(u8, buffer[0..cooked.len]);
            errdefer allocator.free(value);
            try values.append(allocator, .{ .value = value, .owner = owner });
        }
        member_start = member.end + 1;
    }
}

fn isReferenceIdentifier(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name, 0..) |byte, index| {
        if (std.ascii.isAlphabetic(byte) or byte == '_' or byte == '$') continue;
        if (index > 0 and std.ascii.isDigit(byte)) continue;
        return false;
    }
    return true;
}

/// whether the punctuation `text` separates two members of an enum body
///
/// TypeScript builds `node.members` from either a comma or a semicolon, which is what the
/// detector reads, so both spell a member boundary here
fn isEnumMemberSeparator(text: []const u8) bool {
    return std.mem.eql(u8, text, ",") or std.mem.eql(u8, text, ";");
}

/// the value one member of an enum body declares, when it declares one
/// the member's own name is the first token of its slice, which is what the detector reads
/// with `declaration.name.getText()` for every member shape the corpus holds
fn appendConfigValue(
    allocator: std.mem.Allocator,
    tokens: []const ts.Token,
    source: []const u8,
    enum_name: []const u8,
    start: usize,
    end: usize,
    values: *std.ArrayList(rules.ConfigEnumValue),
) !void {
    if (start >= end) return;
    const equals = nextPunctBetween(tokens, start, end, "=") orelse return;
    if (equals + 1 >= end) return;

    const raw = rule_tokens.literalSite(tokens, source, equals + 1) orelse return;
    const buffer = try allocator.alloc(u8, raw.len);
    defer allocator.free(buffer);
    const cooked = ts.decodeStringLiteral(buffer, raw);

    const owner = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ enum_name, tokens[start].text });
    errdefer allocator.free(owner);
    try values.append(allocator, .{
        .value = try allocator.dupe(u8, buffer[0..cooked.len]),
        .owner = owner,
    });
}

/// the first occurrence of the punctuation `text` in `start..end`
fn nextPunctBetween(tokens: []const ts.Token, start: usize, end: usize, text: []const u8) ?usize {
    var index = start;
    while (index < end) : (index += 1) {
        if (tokens[index].isPunct(text)) return index;
    }
    return null;
}

/// every string literal one file holds, in the order the literals appear, which is the order
/// its rows are reported in
///
/// the detector walks every node of a file for these, so there is no gate but the shape: a
/// quoted literal or a template with no substitution, and the value COOKED, because the two
/// sides of the comparison are two JavaScript strings
fn collectLiteralValues(
    allocator: std.mem.Allocator,
    tokens: []const ts.Token,
    source: []const u8,
    values: *std.ArrayList(rules.LiteralValue),
) !void {
    var index: usize = 0;
    while (index < tokens.len) {
        const line = tokens[index].line;
        const raw = rule_tokens.literalSite(tokens, source, index) orelse {
            index += 1;
            continue;
        };
        index += 1;

        const buffer = try allocator.alloc(u8, raw.len);
        defer allocator.free(buffer);
        const cooked = ts.decodeStringLiteral(buffer, raw);
        try values.append(allocator, .{
            .value = try allocator.dupe(u8, buffer[0..cooked.len]),
            .line = line,
        });
    }
}

/// the surface a config file declares, which is its own path minus the suffix
/// the convention is the file's name rather than its directory: `afk.service.config.ts`
/// declares the values of `afk.service.ts`, and a config beside it declares nothing it owns
fn surfaceOfConfig(path: []const u8) []const u8 {
    const suffix = ".config.ts";
    if (std.mem.endsWith(u8, path, suffix)) return path[0 .. path.len - suffix.len];
    return path;
}

/// the config values the run declares, keyed by the surface that declares them and then by
/// the value's cooked text
///
/// the outer keys are views into the run's own path list, which outlives the index, while
/// every value key and owner is the index's copy of what a file declared, because a file's
/// declarations are freed as its rows are reported
fn buildConfigValueIndex(
    allocator: std.mem.Allocator,
    contributions: []const Contribution,
) !std.StringHashMapUnmanaged(rules.ConfigValues) {
    var by_surface: std.StringHashMapUnmanaged(rules.ConfigValues) = .empty;
    for (contributions) |contribution| {
        if (contribution.project.config_values.items.len == 0) continue;

        const entry = try by_surface.getOrPut(allocator, surfaceOfConfig(contribution.path));
        if (!entry.found_existing) entry.value_ptr.* = .empty;

        for (contribution.project.config_values.items) |declared| {
            const owners = try entry.value_ptr.getOrPut(allocator, declared.value);
            if (!owners.found_existing) {
                // a lifetime guard rather than a tidiness one: the merge frees a file's
                // declarations once its rows are reported, while the index answers for every
                // file after it
                owners.key_ptr.* = try allocator.dupe(u8, declared.value);
                owners.value_ptr.* = .{};
            }
            try owners.value_ptr.owners.append(allocator, try allocator.dupe(u8, declared.owner));
        }
    }
    return by_surface;
}

/// the run's fingerprints, built from every file's own contribution
/// every allocation through the arena happens before the struct literal copies the arena,
/// because the arena's state is a value: a copy taken mid-literal misses the buffers a
/// later field allocated, so `deinit` would free only the first
fn buildFingerprintIndex(allocator: std.mem.Allocator, contributions: []const Contribution, with_renamed_bodies: bool) !rules.FingerprintIndex {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const index_allocator = arena.allocator();

    const body_files = try countBodyFingerprintFiles(index_allocator, contributions);
    // a family the run did not collect contributes no site, so these walks are over an empty
    // list when the rule is off and need no gate of their own
    const statement_occurrences = try countStatementOccurrences(index_allocator, contributions);
    const copy_files = try countCopyFiles(index_allocator, contributions);
    // a family the run did not collect contributes no value, so this walk is over an empty
    // map when the rule is off and needs no gate of its own
    const config_values = try buildConfigValueIndex(index_allocator, contributions);
    // a family the run did not collect contributes no site, so this walk is over an empty
    // list when the rule is off and needs no gate of its own
    const computation_files = try countComputationFiles(index_allocator, contributions);
    // this family is gated on its own rule rather than on the collection it reads, because it
    // groups the bodies by text and copies every group's text: a project that enables only the
    // sibling body rule never pays for that walk
    const renamed_bodies: std.StringHashMapUnmanaged(rules.RenamedBody) = if (with_renamed_bodies)
        try buildRenamedBodyIndex(index_allocator, contributions, computation_files)
    else
        .empty;
    return .{
        .arena = arena,
        .body_files = body_files,
        .statement_occurrences = statement_occurrences,
        .copy_files = copy_files,
        .config_values = config_values,
        .computation_files = computation_files,
        .renamed_bodies = renamed_bodies,
    };
}

/// the run's bodies grouped by their collapsed text alone, with the coverage the sibling
/// computation rule already holds inside each one
///
/// the grouping is the renamed body rule's index: the accepted body rule keys a declaration on
/// its name beside its body, so a copy whose author renamed the declaration reports nothing
/// there, and a body the run declares under two names in two files is this rule's case
///
/// a `.smoke.ts` contributes nothing, because its detector skips one at both ends: it is out of
/// the run's grouping and out of its own rows, while the sibling body rule reads it like any
/// other file, which is why the exclusion is here rather than in the collection the two share
fn buildRenamedBodyIndex(
    allocator: std.mem.Allocator,
    contributions: []const Contribution,
    computation_files: std.StringHashMapUnmanaged(rules.FingerprintFiles),
) !std.StringHashMapUnmanaged(rules.RenamedBody) {
    var groups: std.StringHashMapUnmanaged(rules.RenamedBody) = .empty;
    for (contributions, 0..) |contribution, file| {
        if (std.mem.endsWith(u8, contribution.path, rules.smoke_module_suffix)) continue;
        const current: u32 = @intCast(file);
        for (contribution.project.body_fingerprints.items) |fingerprint| {
            const text = fingerprint.bodyText();
            const entry = try groups.getOrPut(allocator, text);
            if (!entry.found_existing) {
                // the map keeps its own copy, because the merge frees a file's fingerprints
                // once its rows are reported while a group answers for every file after it
                entry.key_ptr.* = try allocator.dupe(u8, text);
                entry.value_ptr.* = .{};
            }
            const group = entry.value_ptr;
            // the count is of files rather than declarations, which is the detector's own
            // test, so a file that writes the same body twice counts once
            if (group.files.last_file != current) {
                group.files.last_file = current;
                group.files.files += 1;
                if (group.first_file == null) {
                    group.first_file = try allocator.dupe(u8, contribution.path);
                } else if (group.second_file == null) {
                    group.second_file = try allocator.dupe(u8, contribution.path);
                }
            }
            group.sites += 1;
            try appendDistinctName(allocator, &group.names, fingerprint.name);
        }
    }
    try markCoveredBodies(allocator, contributions, computation_files, &groups);
    return groups;
}

/// `names` with `name` appended unless it is already there
/// the detector holds the names in a set, so two declarations of one name are one name, and
/// the count of distinct names is what tells a renamed copy from a repeat of the same helper
fn appendDistinctName(
    allocator: std.mem.Allocator,
    names: *std.ArrayListUnmanaged([]const u8),
    name: []const u8,
) !void {
    for (names.items) |known| {
        if (std.mem.eql(u8, known, name)) return;
    }
    try names.append(allocator, try allocator.dupe(u8, name));
}

/// whether the sibling computation rule already reports a defect inside each renamed body
///
/// the detector walks the first copy's body and asks whether a computation it holds is written
/// in two files. that is the same question read backwards: a site is inside every body that
/// encloses it, so the innermost collected body around a site is marked, and so is each body
/// above it, because the detector's walk descends through a nested declaration to the site
/// inside it. the walk also BEGINS at the body itself, so a site that is the body, which is
/// what an arrow's expression body is, marks its own body's text
///
/// the marks are keyed by body text, which is what a renamed group is keyed by, and every map
/// here holds views into the run's own contributions, which stay alive for the whole index
/// build
fn markCoveredBodies(
    allocator: std.mem.Allocator,
    contributions: []const Contribution,
    computation_files: std.StringHashMapUnmanaged(rules.FingerprintFiles),
    groups: *std.StringHashMapUnmanaged(rules.RenamedBody),
) !void {
    // the text of every body key, and the key of the body that encloses each one
    var body_text: std.StringHashMapUnmanaged([]const u8) = .empty;
    var enclosing_body: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (contributions) |contribution| {
        if (std.mem.endsWith(u8, contribution.path, rules.smoke_module_suffix)) continue;
        for (contribution.project.body_fingerprints.items) |fingerprint| {
            try body_text.put(allocator, fingerprint.key, fingerprint.bodyText());
            if (fingerprint.enclosing_body) |enclosing| {
                try enclosing_body.put(allocator, fingerprint.key, enclosing);
            }
        }
    }

    var covered: std.StringHashMapUnmanaged(void) = .empty;
    for (contributions) |contribution| {
        if (std.mem.endsWith(u8, contribution.path, rules.smoke_module_suffix)) continue;
        // the bodies of THIS file keyed by the node each one is, because a node is the file's
        // own and two files number the same shape differently
        var body_of_node: std.AutoHashMapUnmanaged(ir.NodeIndex, []const u8) = .empty;
        defer body_of_node.deinit(allocator);
        for (contribution.project.body_fingerprints.items) |fingerprint| {
            try body_of_node.put(allocator, fingerprint.body, fingerprint.bodyText());
        }

        for (contribution.project.computation_sites.items) |site| {
            const owners = computation_files.get(site.key) orelse continue;
            if (owners.files < rules.minimum_duplicate_files) continue;
            if (body_of_node.get(site.node)) |text| try covered.put(allocator, text, {});
            var current = site.enclosing_body;
            while (current) |key| : (current = enclosing_body.get(key)) {
                const text = body_text.get(key) orelse break;
                try covered.put(allocator, text, {});
            }
        }
    }

    var iterator = groups.iterator();
    while (iterator.next()) |entry| {
        entry.value_ptr.covered = covered.contains(entry.key_ptr.*);
    }
}

/// every declaration this file exports that a rule can judge by where it lives
///
/// the front-end models `interface`, `type`, `enum`, `namespace` and `declare` as
/// one node kind with no name and no children, so the keyword and the name come off
/// the declaration's own leading words. `export const enum X` is a legal enum
/// declaration the front-end models as a const declaration, and its leading words
/// still carry `enum`, so the leading words are read before the node's own kind is
fn collectExports(
    allocator: std.mem.Allocator,
    module: *const ir.Module,
    tokens: []const ts.Token,
    exports: *std.ArrayList(rules.ExportedDeclaration),
) !void {
    var child = module.firstChildOf(module.root);
    while (child) |current| : (child = module.nextSiblingOf(current)) {
        if (module.kindOf(current) != .export_decl) continue;
        var declaration = module.firstChildOf(current);
        while (declaration) |candidate| : (declaration = module.nextSiblingOf(candidate)) {
            try collectDeclaredExports(allocator, module, tokens, candidate, exports);
        }
    }
}

/// the names one exported declaration declares, one export each
///
/// a function or a class states its own name, so it is read off the node. a type, an
/// enum and a `const` declaration share one node kind, and `export const enum X` and
/// `export declare enum X` both arrive as declarations whose leading words still carry
/// `enum`, so those are read before the node's own kind is
///
/// a variable statement declares one name per declarator, so `export const a = 1,
/// b = 2` contributes two. a destructured binding contributes none: its names hang off
/// the pattern node rather than the declaration, and the detector reads a binding
/// pattern as no name at all
fn collectDeclaredExports(
    allocator: std.mem.Allocator,
    module: *const ir.Module,
    tokens: []const ts.Token,
    declaration: ir.NodeIndex,
    exports: *std.ArrayList(rules.ExportedDeclaration),
) !void {
    switch (module.kindOf(declaration)) {
        .function_decl => return appendNamedExport(allocator, module, tokens, declaration, .function, exports),
        .class_decl => return appendNamedExport(allocator, module, tokens, declaration, .class, exports),
        .variable_decl, .type_decl => {},
        else => return,
    }

    const from = typemodel.tokenAtOrAfter(tokens, module.spanOf(declaration).start);
    if (exportedKind(tokens, from)) |keyword| {
        return exports.append(allocator, .{
            .name = try allocator.dupe(u8, keyword.name),
            .kind = keyword.kind,
            .line = keyword.line,
        });
    }

    // a variable statement that is not an enum declares its own name per declarator
    if (module.kindOf(declaration) == .variable_decl) {
        try appendDeclaratorExports(allocator, module, declaration, exports);
    }
}

/// one named declaration, when it declares a name at all: `export default function
/// () {}` declares none and is left out, as the detector leaves it
fn appendNamedExport(
    allocator: std.mem.Allocator,
    module: *const ir.Module,
    tokens: []const ts.Token,
    declaration: ir.NodeIndex,
    kind: rules.ExportKind,
    exports: *std.ArrayList(rules.ExportedDeclaration),
) !void {
    const name = module.nodeOf(declaration).name;
    if (name.len == 0) return;
    try exports.append(allocator, .{
        .name = try allocator.dupe(u8, name),
        .kind = kind,
        .line = nameLineOf(module, tokens, declaration, name),
    });
}

/// every name a variable statement declares. only a direct identifier child counts,
/// which is what keeps a destructuring pattern out
fn appendDeclaratorExports(
    allocator: std.mem.Allocator,
    module: *const ir.Module,
    declaration: ir.NodeIndex,
    exports: *std.ArrayList(rules.ExportedDeclaration),
) !void {
    var child = module.firstChildOf(declaration);
    while (child) |current| : (child = module.nextSiblingOf(current)) {
        const node = module.nodeOf(current);
        if (node.kind != .identifier) continue;
        if (node.binding != .variable) continue;
        try exports.append(allocator, .{
            .name = try allocator.dupe(u8, node.name),
            .kind = .variable,
            .line = module.spanOf(current).line,
        });
    }
}

/// the line the declared name sits on, which is where the detector's
/// `name.getStart()` lands. a declaration's own span starts at its first modifier or
/// keyword, so the name is a token to be found rather than a position to be read
fn nameLineOf(
    module: *const ir.Module,
    tokens: []const ts.Token,
    declaration: ir.NodeIndex,
    name: []const u8,
) u32 {
    const span = module.spanOf(declaration);
    var index = typemodel.tokenAtOrAfter(tokens, span.start);
    while (index < tokens.len and tokens[index].start < span.end) : (index += 1) {
        if (tokens[index].kind != .word) continue;
        if (std.mem.eql(u8, tokens[index].text, name)) return tokens[index].line;
    }
    // the name sits inside the declaration's own span for every shape the front-end
    // produces, so this is a floor rather than a case: a declaration whose name could
    // not be found is reported on its own first line instead of being dropped, because
    // a dropped export is a finding the run can no longer reach
    return span.line;
}

/// the keyword, the name and the name's line of an exported statement, when a rule
/// can judge it by where it lives
const ExportedKeyword = struct {
    kind: rules.ExportKind,
    name: []const u8,
    /// the line the name sits on, which is where the detector reports. the export
    /// keyword and the name can sit on different lines, so this is the name's own
    line: u32,
};

/// the declaration an exported statement declares: a type alias or an enum, with the
/// name each one declares
fn exportedKind(tokens: []const ts.Token, from: usize) ?ExportedKeyword {
    const leading = typemodel.leadingWords(tokens, from);
    for (leading, 0..) |word, index| {
        // the name follows the keyword, so a keyword with no name after it declares
        // nothing: `export const type = 1` reads `type` as a name, not as a keyword
        if (index + 1 >= leading.len) return null;
        if (word.isWord("type")) return .{ .kind = .type_alias, .name = leading[index + 1].text, .line = leading[index + 1].line };
        if (word.isWord("enum")) return .{ .kind = .@"enum", .name = leading[index + 1].text, .line = leading[index + 1].line };
    }
    return null;
}

/// the run's import graph: every file's imports resolved against the files of the
/// run, and the strongly connected components of two or more, which are the cycles
///
/// a file can only be reached by a file of its own dagOrder, so the surface
/// firewall cannot see a cycle and the graph has to
///
/// resolution is the run's path set and nothing else, which is what makes an import
/// to a package or to a file outside every source root no edge at all. the three
/// candidates are the specifier itself, the specifier with `.ts`, and its `index.ts`
fn buildProjectIndex(allocator: std.mem.Allocator, contributions: []const Contribution) !rules.ProjectIndex {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const graph_allocator = arena.allocator();

    var by_path: std.StringHashMapUnmanaged(u32) = .empty;
    for (contributions, 0..) |contribution, file| {
        const key = try graph_allocator.dupe(u8, contribution.path);
        try by_path.put(graph_allocator, key, @intCast(file));
    }
    defer by_path.deinit(graph_allocator);

    const paths = try graph_allocator.alloc([]const u8, contributions.len);
    const imports = try graph_allocator.alloc([]const rules.ResolvedImport, contributions.len);
    const exports = try graph_allocator.alloc([]const rules.ExportedDeclaration, contributions.len);
    for (contributions, 0..) |contribution, file| {
        paths[file] = try graph_allocator.dupe(u8, contribution.path);
        imports[file] = try resolveImports(graph_allocator, &by_path, contribution.path, contribution.project.imports.items);
        exports[file] = try copyExports(graph_allocator, contribution.project.exports.items);
    }

    // every allocation through the arena has to happen before the struct literal
    // copies it: the arena's state is a value, and a copy taken mid-literal misses
    // the buffers a later field allocated, so `deinit` would free only the first
    const cycle_of = try findCycles(graph_allocator, imports, contributions.len);
    const importers = try buildImporters(graph_allocator, imports);
    const mention_files = try countMentionFiles(graph_allocator, contributions);
    return .{
        .arena = arena,
        .paths = paths,
        .imports = imports,
        .importers = importers,
        .exports = exports,
        .cycle_of = cycle_of,
        .mention_files = mention_files,
    };
}

/// the declarations one file contributes, copied into the index's own memory: the
/// file's contribution is freed as soon as its rows are reported, and the index
/// outlives it
fn copyExports(allocator: std.mem.Allocator, exports: []const rules.ExportedDeclaration) ![]const rules.ExportedDeclaration {
    const copied = try allocator.alloc(rules.ExportedDeclaration, exports.len);
    for (exports, 0..) |exported, index| {
        copied[index] = .{
            .name = try allocator.dupe(u8, exported.name),
            .kind = exported.kind,
            .line = exported.line,
        };
    }
    return copied;
}

/// the reverse of the import graph: for each file, who imports it and under which
/// names, so a rule that asks who consumes a declaration reads one slot rather than
/// walking every file's imports
fn buildImporters(allocator: std.mem.Allocator, imports: []const []const rules.ResolvedImport) ![]const []const rules.Importer {
    var total: usize = 0;
    for (imports) |own| total += own.len;

    // the prefix sums of the per-file counts give every file its block of one flat
    // list, so the pass stays linear in the files plus the imports rather than in
    // their product
    const starts = try allocator.alloc(usize, imports.len + 1);
    @memset(starts, 0);
    for (imports) |own| {
        for (own) |import| starts[import.target + 1] += 1;
    }
    for (1..starts.len) |index| starts[index] += starts[index - 1];

    const flat = try allocator.alloc(rules.Importer, total);
    const importers = try allocator.alloc([]const rules.Importer, imports.len);
    for (importers, 0..) |*slot, file| slot.* = flat[starts[file]..starts[file + 1]];

    // the cursor is the count list again, so the fill needs no second allocation
    const written = try allocator.alloc(usize, imports.len);
    @memset(written, 0);
    for (imports, 0..) |own, importer_file| {
        for (own) |import| {
            const target = import.target;
            flat[starts[target] + written[target]] = .{ .file = @intCast(importer_file), .names = import.names };
            written[target] += 1;
        }
    }
    return importers;
}

/// every import of one file that points at a file of the run
///
/// a specifier that names no file of the run, or that names the importing file
/// itself, is not an edge: a module cannot depend on itself, and a package or a
/// path outside the lint scope has nothing to point at
fn resolveImports(
    allocator: std.mem.Allocator,
    by_path: *const std.StringHashMapUnmanaged(u32),
    from_path: []const u8,
    imports: []const rules.ImportEdge,
) ![]const rules.ResolvedImport {
    var resolved: std.ArrayList(rules.ResolvedImport) = .empty;
    errdefer resolved.deinit(allocator);

    for (imports) |import| {
        // only a relative specifier is read: a bare one names a package
        if (!std.mem.startsWith(u8, import.specifier, ".")) continue;
        const base = (try paths_mod.resolveRelative(allocator, from_path, import.specifier)) orelse continue;
        const target = targetOf(by_path, base, from_path) orelse continue;

        // the names are the index's own copies, as the imports are: the file's
        // contribution is freed as soon as its rows are reported
        const names = try allocator.alloc([]const u8, import.names.len);
        for (import.names, 0..) |name, index| names[index] = try allocator.dupe(u8, name);
        try resolved.append(allocator, .{ .target = target, .line = import.line, .names = names });
    }
    return resolved.toOwnedSlice(allocator);
}

/// the file of the run a resolved specifier names, or null when it names none
///
/// `base`, `base.ts` and `base/index.ts` are tried in that order, and the import
/// is dropped when the path it names is the importing file: a specifier can walk a
/// module back to itself, which is not a dependency
fn targetOf(by_path: *const std.StringHashMapUnmanaged(u32), base: []const u8, from_path: []const u8) ?u32 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    for (target_candidates) |candidate| {
        const name = std.fmt.bufPrint(&buffer, "{s}{s}{s}", .{ base, candidate.suffix, candidate.extension }) catch return null;
        const file = by_path.get(name) orelse continue;
        if (std.mem.eql(u8, name, from_path)) return null;
        return file;
    }
    return null;
}

/// the names a relative specifier is tried against, in order: the path itself, the
/// path with the source extension, and the path's `index.ts`
const target_candidates = [_]struct { suffix: []const u8, extension: []const u8 }{
    .{ .suffix = "", .extension = "" },
    .{ .suffix = "", .extension = ".ts" },
    .{ .suffix = "/index", .extension = ".ts" },
};

/// label every file that sits in a cycle of two or more
///
/// tarjan's pass, with the recursion made explicit: a repository can hold more
/// files than a thread's stack can hold frames, and the graph is one index per
/// file, so the walk keeps its own stack. a component of one file is not a cycle
/// and keeps `rules.no_cycle`, so the label is the verdict a rule reports on
fn findCycles(allocator: std.mem.Allocator, edges: []const []const rules.ResolvedImport, file_count: usize) ![]const u32 {
    const unvisited = std.math.maxInt(u32);

    const discovery = try allocator.alloc(u32, file_count);
    defer allocator.free(discovery);
    const low_link = try allocator.alloc(u32, file_count);
    defer allocator.free(low_link);
    const on_stack = try allocator.alloc(bool, file_count);
    defer allocator.free(on_stack);
    @memset(discovery, unvisited);
    @memset(on_stack, false);

    const cycle_of: []u32 = try allocator.alloc(u32, file_count);
    @memset(cycle_of, rules.no_cycle);

    var pending: std.ArrayList(u32) = .empty;
    defer pending.deinit(allocator);
    var frames: std.ArrayList(Frame) = .empty;
    defer frames.deinit(allocator);

    var next_discovery: u32 = 0;
    var next_cycle: u32 = 0;

    for (0..file_count) |start| {
        if (discovery[start] != unvisited) continue;

        try pushNode(allocator, &frames, &pending, discovery, low_link, on_stack, &next_discovery, @intCast(start));

        while (frames.items.len > 0) {
            const frame = &frames.items[frames.items.len - 1];
            const node = frame.node;
            const own_edges = edges[node];

            if (frame.cursor < own_edges.len) {
                const target = own_edges[frame.cursor].target;
                frame.cursor += 1;
                if (discovery[target] == unvisited) {
                    try pushNode(allocator, &frames, &pending, discovery, low_link, on_stack, &next_discovery, target);
                } else if (on_stack[target]) {
                    low_link[node] = @min(low_link[node], discovery[target]);
                }
                continue;
            }

            // every edge read, so this node's own component is decided
            if (low_link[node] == discovery[node]) {
                if (popComponent(&pending, on_stack, cycle_of, next_cycle, node)) next_cycle += 1;
            }
            _ = frames.pop();
            if (frames.items.len > 0) {
                const parent = frames.items[frames.items.len - 1].node;
                low_link[parent] = @min(low_link[parent], low_link[node]);
            }
        }
    }

    return cycle_of;
}

/// one node of the component walk, and how many of its edges are read
const Frame = struct {
    node: u32,
    cursor: usize,
};

fn pushNode(
    allocator: std.mem.Allocator,
    frames: *std.ArrayList(Frame),
    pending: *std.ArrayList(u32),
    discovery: []u32,
    low_link: []u32,
    on_stack: []bool,
    next_discovery: *u32,
    node: u32,
) !void {
    discovery[node] = next_discovery.*;
    low_link[node] = next_discovery.*;
    next_discovery.* += 1;
    try pending.append(allocator, node);
    on_stack[node] = true;
    try frames.append(allocator, .{ .node = node, .cursor = 0 });
}

/// pop one component off the walk's stack, labelling its files and returning
/// whether the component is a cycle
///
/// the root is the last file popped, so a component of one is exactly a first pop
/// that is the root, and its label is taken back: a single file is not a cycle and
/// must not read as one
fn popComponent(pending: *std.ArrayList(u32), on_stack: []bool, cycle_of: []u32, label: u32, root: u32) bool {
    var members: usize = 0;
    while (true) {
        const member = pending.pop() orelse break;
        on_stack[member] = false;
        cycle_of[member] = label;
        members += 1;
        if (member == root) break;
    }
    if (members == 1) cycle_of[root] = rules.no_cycle;
    return members > 1;
}

/// the file's bytes, or an empty slice when it cannot be read. an unreadable
/// file produces no finding, which is what a truncated read would also do
fn readSource(io: std.Io, scratch: std.mem.Allocator, project_root: []const u8, path: []const u8) []const u8 {
    const full_path = std.fmt.allocPrint(scratch, "{s}/{s}", .{ project_root, path }) catch return "";
    return std.Io.Dir.cwd().readFileAlloc(io, full_path, scratch, .limited(1 << 21)) catch "";
}

fn isLintableSource(name: []const u8) bool {
    const extensions = [_][]const u8{ ".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs" };
    for (extensions) |extension| {
        if (std.mem.endsWith(u8, name, extension)) return true;
    }
    return false;
}

/// every live pattern needs one of these in the source, so a file without any of
/// them cannot produce a diagnostic and never needs the front-end. this may only
/// *over*-include: `.auto/native-diff.sh` proves over the bench repos, sleepy and
/// the committed corpus that no file it skips was carrying a finding. every
/// needle is the literal a pattern matches, so keep it in step with the rules
fn maybeTrigger(content: []const u8) bool {
    if (containsWord(content, "null")) return true;
    if (containsWord(content, "let")) return true;
    if (containsWord(content, "switch")) return true;
    if (std.mem.indexOf(u8, content, "\u{2014}") != null) return true;
    if (containsWord(content, "for")) return true;
    if (containsWord(content, "as")) return true;
    if (containsWord(content, "throw")) return true;
    if (containsWord(content, "catch")) return true;
    if (std.mem.indexOf(u8, content, "==") != null) return true;
    return containsExportClause(content);
}

/// `word` bounded by non-identifier bytes, so `class` does not answer for `as`
fn containsWord(content: []const u8, word: []const u8) bool {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, content, pos, word)) |found| {
        pos = found + 1;
        if (found > 0 and isIdentifierContinue(content[found - 1])) continue;
        const after = found + word.len;
        if (after < content.len and isIdentifierContinue(content[after])) continue;
        return true;
    }
    return false;
}

/// `export` followed by whitespace or comments then `{`, the shape the re-export
/// rule needs. `export type {` and `export * from` do not answer here, which can
/// only cost a file that has no re-export to find
fn containsExportClause(content: []const u8) bool {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, content, pos, "export")) |found| {
        pos = found + 1;
        if (found > 0 and isIdentifierContinue(content[found - 1])) continue;

        var i = found + "export".len;
        if (i < content.len and isIdentifierContinue(content[i])) continue;

        while (i < content.len) {
            const char = content[i];
            if (char == ' ' or char == '\t' or char == '\r' or char == '\n') {
                i += 1;
                continue;
            }
            if (char == '/' and i + 1 < content.len and content[i + 1] == '/') {
                i += 2;
                while (i < content.len and content[i] != '\n') i += 1;
                continue;
            }
            if (char == '/' and i + 1 < content.len and content[i + 1] == '*') {
                i += 2;
                while (i + 1 < content.len and !(content[i] == '*' and content[i + 1] == '/')) i += 1;
                i = @min(i + 2, content.len);
                continue;
            }
            break;
        }
        if (i < content.len and content[i] == '{') return true;
    }
    return false;
}

fn isIdentifierContinue(char: u8) bool {
    return std.ascii.isAlphanumeric(char) or char == '_' or char == '$';
}

/// whether the front-end gives back the memory it takes
///
/// the parallel scan hands the front-end a region it resets after every file, so
/// freeing a token stream, a tree or a scope table there reclaims nothing while
/// still walking every block the file produced and poisoning each one on the way
/// out. a caller that owns its allocator says `owned`, so a caller that forgets
/// is a leak the unit tests report rather than a silent one
pub const Teardown = enum { owned, reclaimed };

/// tokenise `content`, parse it when a rule needs the tree, and run the rules
///
/// two allocators because the halves have different lifetimes: the front-end's
/// token stream, tree and scope table are dropped when the file is done, while a
/// finding belongs to the run that reports it. the parallel path reuses one arena
/// for the first and builds the second on the shared allocator
pub fn lintContent(
    frontend_allocator: std.mem.Allocator,
    finding_allocator: std.mem.Allocator,
    cfg: *const config.Config,
    contribution: *Contribution,
    rel_path: []const u8,
    content: []const u8,
    /// every file of the run, which `Context.paths` hands to a rule whose verdict
    /// depends on the run rather than on the file
    run_paths: []const []const u8,
    hygiene: bool,
    teardown: Teardown,
) !void {
    contribution.path = rel_path;

    var number_line: u32 = 1;
    const lexed = try ts.tokenizeAll(frontend_allocator, content, &number_line);
    const tokens = lexed.tokens;
    defer if (teardown == .owned) {
        frontend_allocator.free(tokens);
        frontend_allocator.free(lexed.jsx_names);
    };

    var parsed: ?ir.Module = null;
    defer if (teardown == .owned) {
        if (parsed) |*module| module.deinit();
    };
    const needs_config_tree = rules.needsCopyOwners(cfg, hygiene) or
        (rules.needsConfigValues(cfg, hygiene) and std.mem.endsWith(u8, rel_path, ".config.ts"));
    if (rules.needsTree(cfg, hygiene) or needs_config_tree) {
        parsed = ts.parseTokens(frontend_allocator, content, tokens) catch null;
    }

    // every node in walk order, built once: seven consumers used to chase links
    // through the tree separately
    var walk: []ir.WalkEntry = &.{};
    defer if (teardown == .owned) frontend_allocator.free(walk);
    if (parsed) |*module| walk = try module.walkOrder(frontend_allocator);

    var scopes: ?scope.Table = null;
    defer if (teardown == .owned) {
        if (scopes) |*table| table.deinit();
    };
    if (hygiene) {
        if (parsed) |*module| scopes = scope.analyze(frontend_allocator, module, tokens, lexed.jsx_names, walk) catch null;
    }

    // the return types this file contributes to the run's index. a rule that judges
    // a call by how its callee is declared needs them, and only a file the run
    // parses can contribute any
    const project_wanted = rules.needsProject(cfg, hygiene);
    if (project_wanted) {
        if (parsed) |*module| {
            try typemodel.declaredReturns(finding_allocator, tokens, module, content, &contribution.project.declared_returns);
        }
    }

    // what this file contributes to the run's project index: the imports a rule that
    // judges a file by what it links to needs, the declarations a rule that judges
    // where a declaration lives needs, and the names a rule that asks who else knows
    // one reads. the merge resolves all three once every file has been read, because
    // none of the questions can be answered from one file
    if (rules.needsProjectIndex(cfg, hygiene)) {
        if (parsed) |*module| {
            try collectImports(finding_allocator, module, &contribution.project.imports);
            try collectExports(finding_allocator, module, tokens, &contribution.project.exports);
        }
        // the names come from the token stream rather than the tree, because a name
        // is spelled the same wherever it stands: a type annotation, a JSX tag and a
        // member access all name something, and only the tree's expression positions
        // reach the tree as nodes
        try collectMentions(finding_allocator, tokens, &contribution.project.mentions);
    }

    // the function bodies this file offers to the run's fingerprints
    // the family is gated
    // apart from the graph, because the bodies are the heavy half of the two: a project
    // that enables only the statement or copy rules never pays for the walk
    // the gate is a
    // cost one rather than a verdict one, because a run that collects bodies it has no rule
    // for reports the same rows
    if (rules.needsBodyFingerprints(cfg, hygiene)) {
        if (parsed) |*module| {
            try collectBodyFingerprints(finding_allocator, module, tokens, walk, &contribution.project.body_fingerprints);
        }
    }

    // the statement literals this file offers to the run's fingerprints
    // the family is gated
    // apart from the bodies' because the two read different text, and this one needs no
    // parse: the literals are already in the token stream in front of it
    if (rules.needsStatementText(cfg, hygiene)) {
        try collectStatementSites(finding_allocator, tokens, &contribution.project.statement_sites);
    }

    // the user-facing copy literals this file offers to the run's fingerprints
    // the family is
    // gated apart from the other two for the same reason, and this one reads the token
    // stream's own literal sites, so it needs no parse either
    if (rules.needsCopyOwners(cfg, hygiene)) {
        try collectCopySites(finding_allocator, tokens, content, &contribution.project.copy_sites);
        // the file's config weight comes with the copy sites, because the copy rule is the one
        // reader of it and this is the gate that rule already runs under: a second pass of the
        // token stream for a count nothing else reads would be paid for by every project
        contribution.project.config_weight = config_weight.entries(tokens, content, if (parsed) |*module| module else null);
        contribution.project.config_sibling_exists = config_weight.siblingConfigExists(run_paths, rel_path);
    }

    // the config values this file declares and the literals it holds, which the rule about a
    // literal retyping a config value reads from both ends
    // one gate for the two, because one rule needs both and neither is collected apart from
    // the other
    if (rules.needsConfigValues(cfg, hygiene)) {
        if (std.mem.endsWith(u8, rel_path, ".config.ts")) {
            if (parsed) |*module| try collectConfigEnumValues(finding_allocator, tokens, content, module, &contribution.project.config_values);
        }
        try collectLiteralValues(finding_allocator, tokens, content, &contribution.project.literal_values);
    }

    // the computation expressions this file offers to the run's fingerprints
    // the family is
    // gated apart from the others for the same reason, and it reads the tree rather than the
    // token stream: the count a site carries is a sum over its own subtree
    // it comes after the
    // bodies' gate because a site resolves the body around it against the file's own
    // fingerprints, which that gate collected
    if (rules.needsComputationSites(cfg, hygiene)) {
        if (parsed) |*module| {
            try collectComputationSites(finding_allocator, module, tokens, rel_path, contribution.project.body_fingerprints.items, &contribution.project.computation_sites);
        }
    }

    var context = rules.Context{
        .allocator = finding_allocator,
        .cfg = cfg,
        .findings = &contribution.findings,
        .path = rel_path,
        .source = content,
        .tokens = tokens,
        .module = if (parsed) |*module| module else null,
        .scopes = if (scopes) |*table| table else null,
        .walk = walk,
        .paths = run_paths,
        .hygiene = hygiene,
        .project = if (project_wanted) &contribution.project else null,
    };
    try rules.run(&context);
}

// ── tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

test "constant object metadata cooks values and retains named owners" {
    const source =
        \\export const Status = { Active: 'act\u0069ve', 'Esc\u0061ped': 'it\'s ready', Count: 3, Enabled: true } as const;
        \\export const Frozen = Object.freeze({ Ready: `ready`, Off: false } as const);
        \\export const PlainFrozen = Object.freeze({ Sealed: 'sealed', Count: 2 });
        \\enum Legacy { Old = 'active' }
        \\
    ;
    const allocator = testing.allocator;
    var line: u32 = 1;
    const tokens = try ts.tokenize(allocator, source, &line);
    defer allocator.free(tokens);
    var values: std.ArrayList(rules.ConfigEnumValue) = .empty;
    defer {
        for (values.items) |value| {
            allocator.free(value.value);
            allocator.free(value.owner);
        }
        values.deinit(allocator);
    }
    var module = try ts.parseTokens(allocator, source, tokens);
    defer module.deinit();
    try collectConfigEnumValues(allocator, tokens, source, &module, &values);
    try testing.expectEqual(@as(usize, 5), values.items.len);
    try testing.expectEqualStrings("Status.Active", values.items[0].owner);
    try testing.expectEqualStrings("active", values.items[0].value);
    try testing.expectEqualStrings("Status.Escaped", values.items[1].owner);
    try testing.expectEqualStrings("it's ready", values.items[1].value);
    try testing.expectEqualStrings("Frozen.Ready", values.items[2].owner);
    try testing.expectEqualStrings("ready", values.items[2].value);
    try testing.expectEqualStrings("PlainFrozen.Sealed", values.items[3].owner);
    try testing.expectEqualStrings("sealed", values.items[3].value);
    // Preserve declaration order when legacy and object owners share a value.
    try testing.expectEqualStrings("Legacy.Old", values.items[4].owner);
}

test "constant object metadata excludes nested dynamic spread and textual lookalikes" {
    const source =
        \\export const Nested = { A: { B: 'nested' } } as const;
        \\export const Dynamic = { A: pick('dynamic', 'other') } as const;
        \\export const Mixed = { A: 'not-owned', B: pick() } as const;
        \\export const Spread = { A: 'spread', ...other } as const;
        \\export const FrozenDynamic = Object.freeze({ A: pick('dynamic') });
        \\export const FrozenArray = Object.freeze(['array', 'tuple'] as const);
        \\export const FrozenPlainArray = Object.freeze(['array', 'tuple']);
        \\export const Computed = { [key]: 'computed' } as const;
        \\const ordinary = { enum: true };
        \\function afterProperty() { const bogus = 'not-owned'; }
        \\function local() { const Local = { A: 'local' } as const; }
        \\declare module 'remote' { export const Ambient = { A: 'ambient' } as const; }
        \\// export const Comment = { A: 'comment' } as const;
        \\const text = "const Fake = { A: 'fake' } as const;";
        \\
    ;
    const allocator = testing.allocator;
    var line: u32 = 1;
    const tokens = try ts.tokenize(allocator, source, &line);
    defer allocator.free(tokens);
    var values: std.ArrayList(rules.ConfigEnumValue) = .empty;
    defer values.deinit(allocator);
    var module = try ts.parseTokens(allocator, source, tokens);
    defer module.deinit();
    try collectConfigEnumValues(allocator, tokens, source, &module, &values);
    try testing.expectEqual(@as(usize, 0), values.items.len);
}

test "a generic satisfies expression does not turn the following if into a call" {
    const allocator = testing.allocator;
    const cfg = config.Config{
        .surfaces = &.{},
        .layers = .{ .cosmetic = false, .structural = false, .resilience = true, .behavioural = true },
    };
    const source =
        \\type C<T> = T;
        \\const a = true ? 0 : (0 satisfies C<number>);
        \\if (true) { throw new Error("reported"); }
        \\
    ;
    var contribution = Contribution{};
    defer contribution.deinit(allocator);
    try lintContent(allocator, allocator, &cfg, &contribution, "satisfies.ts", source, &.{}, false, .owned);
    try testing.expectEqual(@as(usize, 1), contribution.findings.items.len);
    try testing.expectEqualStrings(rules.throw_stmt, contribution.findings.items[0].message);
    try testing.expectEqual(@as(u32, 3), contribution.findings.items[0].line);
}

test "a component of one file is not a cycle, and a mutual pair is one component" {
    const allocator = std.testing.allocator;

    // 0 and 1 reach each other. 2 only points into that pair, 3 reaches 4 one way,
    // and 5 stands alone. 6 points into the pair too and then into its own cycle
    // with 7, which is the cross edge into an already finished component: reaching
    // the pair back would make 6 look like part of it and lose the cycle with 7
    const edges = [_][]const rules.ResolvedImport{
        &.{.{ .target = 1, .line = 1 }},
        &.{.{ .target = 0, .line = 2 }},
        &.{.{ .target = 0, .line = 3 }},
        &.{.{ .target = 4, .line = 4 }},
        &.{},
        &.{},
        &.{ .{ .target = 0, .line = 6 }, .{ .target = 7, .line = 7 } },
        &.{.{ .target = 6, .line = 8 }},
    };
    const cycle_of = try findCycles(allocator, &edges, edges.len);
    defer allocator.free(cycle_of);

    try testing.expect(cycle_of[0] != rules.no_cycle);
    try testing.expectEqual(cycle_of[0], cycle_of[1]);
    try testing.expectEqual(rules.no_cycle, cycle_of[2]);
    try testing.expectEqual(rules.no_cycle, cycle_of[3]);
    try testing.expectEqual(rules.no_cycle, cycle_of[4]);
    try testing.expectEqual(rules.no_cycle, cycle_of[5]);
    try testing.expect(cycle_of[6] != rules.no_cycle);
    try testing.expectEqual(cycle_of[6], cycle_of[7]);
    // the two cycles are separate components, which is what makes a file's row its
    // own closing import rather than any import that lands on a cycle
    try testing.expect(cycle_of[6] != cycle_of[0]);
}

test "a specifier resolves by its path, and only a relative one is an edge" {
    const allocator = std.testing.allocator;

    var contributions = [_]Contribution{
        .{ .path = "src/db/a.repo.ts" },
        .{ .path = "src/db/b.repo.ts" },
        .{ .path = "src/db/nested/index.ts" },
        .{ .path = "src/db/c.repo.ts" },
    };
    defer for (&contributions) |*contribution| contribution.deinit(allocator);

    const sources = [_]struct { file: usize, specifier: []const u8, line: u32 }{
        // the path itself, with the extension
        .{ .file = 0, .specifier = "./b.repo.ts", .line = 1 },
        // a directory's `index.ts`
        .{ .file = 0, .specifier = "./nested", .line = 2 },
        // the path with the extension added
        .{ .file = 1, .specifier = "./a.repo.ts", .line = 3 },
        // a climb out of a nested directory, back to the file the first import
        // already reached
        .{ .file = 2, .specifier = "../a.repo.ts", .line = 4 },
        // a bare specifier names a package, and this one is the same directory's
        // file spelled without the `./` that would make it relative
        .{ .file = 3, .specifier = "@lib/helper", .line = 5 },
        .{ .file = 3, .specifier = "a.repo.ts", .line = 6 },
        // a path the run never read names nothing, and a module cannot depend on
        // itself
        .{ .file = 3, .specifier = "./missing.repo", .line = 7 },
        .{ .file = 3, .specifier = "./c.repo.ts", .line = 8 },
        .{ .file = 3, .specifier = "../../../outside/x.repo", .line = 9 },
    };
    for (sources) |source| {
        try contributions[source.file].project.imports.append(allocator, .{
            .specifier = try allocator.dupe(u8, source.specifier),
            .line = source.line,
        });
    }

    var graph = try buildProjectIndex(allocator, &contributions);
    defer graph.deinit();

    try testing.expectEqual(@as(usize, 2), graph.imports[0].len);
    try testing.expectEqual(@as(u32, 1), graph.imports[0][0].target);
    try testing.expectEqual(@as(u32, 2), graph.imports[0][1].target);
    try testing.expectEqual(@as(u32, 0), graph.imports[1][0].target);
    try testing.expectEqual(@as(u32, 0), graph.imports[2][0].target);
    try testing.expectEqual(@as(usize, 0), graph.imports[3].len);

    // 0 and 1 import each other and 0 also imports 2, which imports 0 back, so all
    // three are one component. 3's specifiers resolved to nothing, so it stands
    // alone and keeps no label
    try testing.expectEqual(graph.cycle_of[0], graph.cycle_of[1]);
    try testing.expect(graph.cycle_of[0] != rules.no_cycle);
    try testing.expectEqual(graph.cycle_of[0], graph.cycle_of[2]);
    try testing.expectEqual(rules.no_cycle, graph.cycle_of[3]);
}

/// every code point `/\s/` matches, which is the set the collapse has to fold: a body
/// written with one of them keys differently from the detector's, so a missed member splits
/// one group into two and moves the rule's whole site set
///
/// the ASCII half is `std.ascii.isWhitespace` and the rest is the unicode list
/// `src/rules/tokens.zig` holds plus the en-to-hair run, spelled out here as the spec rather
/// than read back from the implementation, so a change to either list fails this test instead
/// of agreeing with it
const foldable_spaces = [_]u21{
    0x0009, 0x000a, 0x000b, 0x000c, 0x000d, 0x0020, // the ASCII whitespace
    0x00a0, // the no-break space
    0x1680, // the ogham space
    0x2000,
    0x2001,
    0x2002,
    0x2003,
    0x2004,
    0x2005,
    0x2006,
    0x2007,
    0x2008,
    0x2009,
    0x200a, // the en-to-hair space run, which is a range rather than a list
    0x2028, 0x2029, // the two line separators
    0x202f, 0x205f, 0x3000, // the narrow no-break, medium mathematical and ideographic spaces
    0xfeff, // the byte-order mark
};

/// code points that sit next to the set above and that `/\s/` does not match, so the
/// collapse has to keep them: the neighbours of both ends of the ASCII range and of the
/// en-to-hair run, the two separator-like characters a hand-written list is most likely to
/// take with it, and one ordinary non-space of each width
const kept_code_points = [_]u21{
    0x001f,
    0x0021,
    0x007f,
    0x00ad, // the soft hyphen, which is not a space
    0x1681,
    0x180e, // the mongolian vowel separator, dropped from the JavaScript set
    0x1fff,
    0x200b, // the zero-width space, which is not a space
    0x2014, // the em dash
    0x2060, // the word joiner
    0x3001, // the ideographic comma
};

test "the collapse folds every code point JavaScript's whitespace matches, and keeps the rest" {
    var input: [256]u8 = undefined;
    var written: usize = 0;
    // a letter between every space, so each one is interior and the trim cannot hide it
    for (foldable_spaces) |codepoint| {
        input[written] = 'a';
        written += 1;
        written += try std.unicode.utf8Encode(codepoint, input[written..]);
    }
    input[written] = 'a';
    written += 1;

    var expected: [128]u8 = undefined;
    expected[0] = 'a';
    var expected_len: usize = 1;
    for (foldable_spaces) |_| {
        expected[expected_len] = ' ';
        expected[expected_len + 1] = 'a';
        expected_len += 2;
    }

    var destination: [256]u8 = undefined;
    const collapsed = collapseWhitespace(&destination, input[0..written]);
    // one space per run, and one letter more than there are spaces
    try testing.expectEqualStrings(expected[0..expected_len], destination[0..collapsed.len]);
    try testing.expectEqual(expected_len, collapsed.units);

    // and the code points around them come through byte for byte
    // every one of them sits below the astral planes, so it is one UTF-16 unit however
    // many bytes it takes: a two-byte soft hyphen and a three-byte em dash are both one
    // the unit count is written out rather than read from `utf16_basic_units`, because an
    // expectation built from the constant the implementation reads moves with it and catches
    // nothing
    const surrounding_letters: usize = 2;
    const bmp_units: usize = 1;
    for (kept_code_points) |codepoint| {
        var kept_input: [8]u8 = undefined;
        kept_input[0] = 'a';
        const width = try std.unicode.utf8Encode(codepoint, kept_input[1..]);
        kept_input[1 + width] = 'b';
        const kept_text = kept_input[0 .. surrounding_letters + width];
        const kept_collapsed = collapseWhitespace(&destination, kept_text);
        try testing.expectEqualStrings(kept_text, destination[0..kept_collapsed.len]);
        try testing.expectEqual(surrounding_letters + bmp_units, kept_collapsed.units);
        try testing.expectEqual(surrounding_letters + width, kept_collapsed.len);
    }
}

test "the collapse trims both ends and counts a surrogate pair as two UTF-16 units" {
    // a body written with a leading and a trailing space of the unicode set, two runs of
    // ASCII spaces, and one astral character: the gate is measured on the collapsed text in
    // UTF-16 code units, so the emoji is two of them while its four bytes are four
    const source = "\u{00a0}\u{3000}  value \u{2009} \u{1f600}  \u{feff}\n";

    var destination: [64]u8 = undefined;
    const collapsed = collapseWhitespace(&destination, source);

    try testing.expectEqualStrings("value \u{1f600}", destination[0..collapsed.len]);
    // the word, the one space the run folded to, and the surrogate pair's two units, which
    // is the one count this test exists to pin: it is written out rather than read from
    // `utf16_astral_units`, which the implementation reads too
    const astral_units: usize = 2;
    try testing.expectEqual("value".len + 1 + astral_units, collapsed.units);
    // and the byte length is the four bytes the astral character takes rather than its two
    // units
    try testing.expectEqual("value".len + 1 + "\u{1f600}".len, collapsed.len);
}

test "a file the front-end half modelled reports what the rules can see" {
    const a = testing.allocator;
    const cfg = config.Config{
        .surfaces = &.{},
        .layers = .{ .cosmetic = false, .structural = false, .resilience = true, .behavioural = true },
    };

    // the unlinked shape this test was written for no longer comes out of the front-end: a
    // statement level decorator used to leave the name inside `@sealed` a node no link from
    // the root reached, and `src/lang/ts.zig` now adopts that run into the declaration it
    // decorates. the walk's tail stays pinned by construction in `src/ir.zig`'s "the walk
    // covers a node no chain from the root reaches", so what is left here is the half a
    // parse can still produce, and the array leaves room for the next one
    const cases = [_]struct { source: []const u8, orphaned: bool, finding_count: usize, throw_line: u32 }{
        // a `switch` body the front-end skips: every node of it is linked, so `unknownCount`
        // sees the whole shape and no walk comes back short
        .{
            .source =
            \\switch (kind) { let spare = 1; }
            \\if (true) { throw new Error("unmodelled"); }
            \\
            ,
            .orphaned = false,
            .finding_count = 2,
            .throw_line = 2,
        },
    };

    for (cases) |case| {
        var line: u32 = 1;
        const lexed = try ts.tokenizeAll(a, case.source, &line);
        defer a.free(lexed.tokens);
        defer a.free(lexed.jsx_names);
        var module = try ts.parseTokens(a, case.source, lexed.tokens);
        defer module.deinit();
        const walk = try module.walkOrder(a);
        defer a.free(walk);

        // the shape each case is here for, and the invariant that has to hold whatever the
        // front-end does with it: every node of the module is walked, once
        try testing.expect(module.unknownCount() > 0);
        try testing.expectEqual(case.orphaned, module.hasOrphanedNode());
        try testing.expectEqual(module.nodes.items.len, walk.len);

        var contribution = Contribution{};
        defer contribution.deinit(a);
        try lintContent(a, a, &cfg, &contribution, "half-modelled.ts", case.source, &.{}, false, .owned);

        // the throw is in the part of the file the front-end did model, and it is reported
        // rather than the file being declined whole
        try testing.expectEqual(case.finding_count, contribution.findings.items.len);
        var thrown_at: ?u32 = null;
        for (contribution.findings.items) |finding| {
            if (std.mem.eql(u8, finding.message, rules.throw_stmt)) thrown_at = finding.line;
        }
        try testing.expectEqual(@as(?u32, case.throw_line), thrown_at);
    }
}
