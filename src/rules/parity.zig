const std = @import("std");
const config = @import("../config.zig");
const corpus = @import("../corpus.zig");
const engine = @import("../engine.zig");
const lint = @import("../lint.zig");
const rules = @import("../rules.zig");
const sweep_roots = @import("build_options").sweep_roots;

// the differential test for the rule migration
//
// `src/lint.zig` is the token-level engine grimuah shipped, verified against
// biome 2.5.11's plugin engine while biome was the oracle. this test runs both
// it and the engine in `src/engine.zig` plus `src/rules/` over every lintable
// file of the committed corpus and fails on any difference in (line, layer,
// severity, message). moving a rule to a different reader has to be invisible
//
// the guard covers the rules the token engine has, which is the set the
// migration moved. a rule added since has no twin in `src/lint.zig`, so its
// findings are dropped from both sides before the comparison and
// `tests/oracle/` is what pins it
//
// a rule says whether it is one of the covered ones with `oracle`, and the test
// below holds that claim to the drop rule: what it keeps is exactly what the
// field flags. the two ways the claim can go wrong are a rule whose text is a
// template, which no finding equals, and a rule in a layer the sweep does not
// run, which reports nothing to compare
//
// a root named by `-Dsweep-roots=` is swept as well, which is how the same
// differential runs over a live tree. the corpus is what gates, so the sweep is
// the opt-in: only files the repository carries decide whether this test passes
//
// a pass prints nothing, which zig 0.17's `zig build test` requires: it reads any
// stderr from the run as a failed command

// per-file detail stops after this many differing files, the totals still count
// every one, so a broken run reports its scale rather than its whole diff
const printed_differences_cap = 20;

/// the sweep runs the engine with the hygiene layer off, because `src/lint.zig`
/// carries no hygiene rule at all: a hygiene finding has no twin to compare
/// against, so `tests/oracle/hygiene-corpus.tsv` is what pins that layer
const sweep_runs_hygiene = false;

const Totals = struct {
    files: usize = 0,
    with_findings: usize = 0,
    differences: usize = 0,
    /// how many kept token findings each rule of the table accounted for,
    /// which is what proves the scheduled corpus exercises the rules the
    /// differential claims to compare rather than only naming them
    compared_hits: [rules.all.len]u32 = @splat(0),
    /// the first rule the token engine reports while its flag denies the
    /// comparison, which is a flag that understates what the differential does
    denied_rule: ?usize = null,
};

test "the engine reports what the token engine reports" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const cfg = config.Config{
        .surfaces = &.{},
        .layers = .{ .cosmetic = true, .structural = true, .resilience = true, .behavioural = true },
    };

    var totals: Totals = .{};
    try sweepRoot(&totals, allocator, io, &cfg, corpus.root);
    var extra_roots = std.mem.tokenizeScalar(u8, sweep_roots, ':');
    while (extra_roots.next()) |root| try sweepRoot(&totals, allocator, io, &cfg, root);

    // a corpus this small, or a tree that vanished, would leave the loop with
    // nothing to compare and report the silence of a passing run
    if (totals.files == 0) {
        std.debug.print("parity: {s} holds no lintable file\n", .{corpus.root});
        return error.EmptyCorpus;
    }
    if (totals.differences == 0) return;
    std.debug.print(
        "parity: {d} files, {d} with findings, {d} differing\n",
        .{ totals.files, totals.with_findings, totals.differences },
    );
    try std.testing.expectEqual(@as(usize, 0), totals.differences);
}

/// compare both engines over every lintable file under `root`, which a missing
/// directory fails: a root the caller named is either there or a typo
fn sweepRoot(totals: *Totals, allocator: std.mem.Allocator, io: std.Io, cfg: *const config.Config, root: []const u8) !void {
    var directory = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer directory.close(io);

    var walker = try directory.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.indexOf(u8, entry.path, "node_modules") != null) continue;
        if (!isLintableSource(entry.basename)) continue;

        const source = directory.readFileAlloc(io, entry.path, allocator, .limited(1 << 20)) catch continue;
        defer allocator.free(source);
        totals.files += 1;

        var reference: std.ArrayList(lint.Finding) = .empty;
        defer {
            for (reference.items) |finding| allocator.free(finding.path);
            reference.deinit(allocator);
        }
        try lint.lintContent(allocator, cfg, &reference, entry.path, source);

        var candidate: engine.Contribution = .{};
        defer candidate.deinit(allocator);
        try engine.lintContent(allocator, allocator, cfg, &candidate, entry.path, source, &.{entry.path}, sweep_runs_hygiene, .owned);

        dropUncovered(totals, &reference);
        dropUncoveredEngine(&candidate.findings);

        if (reference.items.len != 0) totals.with_findings += 1;
        if (reference.items.len == candidate.findings.items.len and sameFindings(reference.items, candidate.findings.items)) continue;
        totals.differences += 1;
        if (totals.differences > printed_differences_cap) continue;
        std.debug.print("parity: {s}: token engine {d} finding(s), engine {d}\n", .{ entry.path, reference.items.len, candidate.findings.items.len });
        for (reference.items) |finding| {
            std.debug.print("  token  line {d} [{s}] {s} ({s})\n", .{ finding.line, finding.layer, finding.message, @tagName(finding.severity) });
        }
        for (candidate.findings.items) |finding| {
            std.debug.print("  engine line {d} [{s}] {s} ({s})\n", .{ finding.line, finding.layer, finding.message, @tagName(finding.severity) });
        }
    }
}

/// whether `message` belongs to a rule the differential compares, i.e. one the
/// token engine can have an opinion about
fn tokenOracleCovers(message: []const u8) bool {
    return oracleRule(message) != null;
}

/// the index of the rule whose findings carry `message`, or null when the
/// differential compares no rule of that shape
fn oracleRule(message: []const u8) ?usize {
    for (rules.all, 0..) |rule, rule_index| {
        if (!comparable(rule)) continue;
        if (templateMatches(rule.message, message)) return rule_index;
    }
    return null;
}

/// the index of the rule whose own text carries `message`, whatever its flag
/// says, which is the rule the token engine has an opinion about
fn ruleCarrying(message: []const u8) ?usize {
    for (rules.all, 0..) |rule, rule_index| {
        if (templateMatches(rule.message, message)) return rule_index;
    }
    return null;
}

/// whether the differential holds `rule` to the token engine: the rule asks for
/// the comparison, and it reports in a layer the sweep runs
fn comparable(rule: rules.Rule) bool {
    return rule.oracle and layerIsCompared(rule);
}

/// whether the sweep runs the layer `rule` reports in. it calls the engine with
/// the hygiene layer off, so a rule there reports nothing either engine can be
/// held to
fn layerIsCompared(rule: rules.Rule) bool {
    if (rule.layer == .hygiene) return sweep_runs_hygiene;
    return true;
}

/// whether `message` is one a rule whose text is `template` produces
///
/// a rule whose sentence depends on the finding carries a placeholder, and the
/// finding carries the formatted text, so the literal stretches around each
/// placeholder are what the two agree on. equality over the whole string would
/// drop every finding of such a rule without a word
fn templateMatches(template: []const u8, message: []const u8) bool {
    if (std.mem.indexOfScalar(u8, template, '{') == null) return std.mem.eql(u8, template, message);

    var template_index: usize = 0;
    var run_start: usize = 0;
    var message_index: usize = 0;
    while (true) {
        const placeholder_at = std.mem.indexOfScalarPos(u8, template, template_index, '{') orelse template.len;
        const run = template[run_start..placeholder_at];
        if (placeholder_at == template.len) {
            // the run after the last placeholder closes the message, and it may
            // not reach back into the text a placeholder already stood for
            return std.mem.endsWith(u8, message, run) and message.len >= message_index + run.len;
        }
        if (run_start == 0) {
            if (!std.mem.startsWith(u8, message, run)) return false;
            message_index = run.len;
        } else {
            message_index = (std.mem.indexOfPos(u8, message, message_index, run) orelse return false) + run.len;
        }
        run_start = (std.mem.indexOfScalarPos(u8, template, placeholder_at, '}') orelse return false) + 1;
        template_index = run_start;
    }
}

fn dropUncovered(totals: *Totals, findings: *std.ArrayList(lint.Finding)) void {
    var kept: usize = 0;
    for (findings.items) |finding| {
        if (oracleRule(finding.message)) |rule_index| {
            totals.compared_hits[rule_index] += 1;
            findings.items[kept] = finding;
            kept += 1;
            continue;
        }
        // a message a rule of the table carries and no flag credits is a
        // comparison the differential makes while the flag denies it
        if (ruleCarrying(finding.message)) |rule_index| {
            totals.denied_rule = totals.denied_rule orelse rule_index;
        }
        std.testing.allocator.free(finding.path);
    }
    findings.shrinkRetainingCapacity(kept);
}

fn dropUncoveredEngine(findings: *std.ArrayList(engine.Finding)) void {
    var kept: usize = 0;
    for (findings.items) |finding| {
        if (!tokenOracleCovers(finding.message)) {
            std.testing.allocator.free(finding.path);
            std.testing.allocator.free(finding.message);
            continue;
        }
        findings.items[kept] = finding;
        kept += 1;
    }
    findings.shrinkRetainingCapacity(kept);
}

/// findings as a multiset: the two engines may report them in a different order,
/// so both sides are sorted and compared in step
fn sameFindings(reference: []lint.Finding, candidate: []engine.Finding) bool {
    if (reference.len != candidate.len) return false;
    std.mem.sort(lint.Finding, reference, {}, referenceLessThan);
    std.mem.sort(engine.Finding, candidate, {}, candidateLessThan);

    for (reference, candidate) |wanted, actual| {
        if (actual.line != wanted.line) return false;
        if (!sameSeverity(actual.severity, wanted.severity)) return false;
        if (!std.mem.eql(u8, actual.layer, wanted.layer)) return false;
        if (!std.mem.eql(u8, actual.message, wanted.message)) return false;
    }
    return true;
}

fn referenceLessThan(_: void, left: lint.Finding, right: lint.Finding) bool {
    return orderLessThan(left.line, left.layer, left.message, left.severity == .err, right.line, right.layer, right.message, right.severity == .err);
}

fn candidateLessThan(_: void, left: engine.Finding, right: engine.Finding) bool {
    return orderLessThan(left.line, left.layer, left.message, left.severity == .err, right.line, right.layer, right.message, right.severity == .err);
}

fn orderLessThan(
    left_line: u32,
    left_layer: []const u8,
    left_message: []const u8,
    left_is_error: bool,
    right_line: u32,
    right_layer: []const u8,
    right_message: []const u8,
    right_is_error: bool,
) bool {
    if (left_line != right_line) return left_line < right_line;
    if (left_is_error != right_is_error) return left_is_error;
    const layer_order = std.mem.order(u8, left_layer, right_layer);
    if (layer_order != .eq) return layer_order == .lt;
    return std.mem.order(u8, left_message, right_message) == .lt;
}

fn sameSeverity(candidate: engine.Severity, reference: lint.Severity) bool {
    return switch (reference) {
        .err => candidate == .err,
        .warn => candidate == .warn,
    };
}

fn isLintableSource(name: []const u8) bool {
    const extensions = [_][]const u8{ ".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs" };
    for (extensions) |extension| {
        if (std.mem.endsWith(u8, name, extension)) return true;
    }
    return false;
}

test "the oracle flag names exactly the rules the differential compares" {
    const allocator = std.testing.allocator;

    // a rule flagged for the comparison has to be one `tokenOracleCovers` keeps,
    // or every finding it reports is dropped from both sides and the run reports
    // the silence of an agreement nobody checked. the witness is the sentence the
    // rule's own text produces, which is what a finding carries
    for (rules.all) |rule| {
        const witness = try witnessMessage(allocator, rule.message);
        defer allocator.free(witness);
        const claimed = rule.oracle;
        const compared = layerIsCompared(rule) and tokenOracleCovers(witness);
        if (claimed == compared) continue;
        std.debug.print(
            "oracle: {s} claims {s} and the differential {s} it\n",
            .{ rule.name, if (claimed) "the comparison" else "nothing", if (compared) "compares" else "drops" },
        );
        return error.OracleFlagDisagrees;
    }

    // the twin in `src/lint.zig` is the other half of the claim, and no reading of
    // this table can see it, so the corpus answers instead: a rule flagged for the
    // comparison must be one the token engine actually reported on a committed
    // file. a flag naming a rule the token engine does not answer for is exactly
    // what made five of them mean nothing
    const cfg = config.Config{
        .surfaces = &.{},
        .layers = .{ .cosmetic = true, .structural = true, .resilience = true, .behavioural = true },
    };
    var totals: Totals = .{};
    try sweepRoot(&totals, allocator, std.testing.io, &cfg, corpus.root);
    for (rules.all, 0..) |rule, rule_index| {
        if (!comparable(rule)) continue;
        if (totals.compared_hits[rule_index] != 0) continue;
        std.debug.print("oracle: no file of {s} shows the token engine reporting {s}\n", .{ corpus.root, rule.name });
        return error.OracleRuleUnseen;
    }

    // and the other way round: a flag read as off while the token engine reports
    // the rule is a comparison the differential makes and nothing credits, which
    // is the same lost agreement arriving from the quiet side
    if (totals.denied_rule) |rule_index| {
        std.debug.print("oracle: the token engine reports {s}, which its flag denies\n", .{rules.all[rule_index].name});
        return error.OracleRuleDenied;
    }
}

/// the sentence `template` produces, with each placeholder standing in for a
/// value of its own kind. a rule whose text depends on the finding is compared by
/// this shape rather than by the template, so this is what a finding of that rule
/// looks like to the differential
fn witnessMessage(allocator: std.mem.Allocator, template: []const u8) ![]u8 {
    if (std.mem.indexOfScalar(u8, template, '{') == null) return allocator.dupe(u8, template);

    var message: std.ArrayList(u8) = .empty;
    errdefer message.deinit(allocator);
    var index: usize = 0;
    while (index < template.len) {
        if (template[index] != '{') {
            try message.append(allocator, template[index]);
            index += 1;
            continue;
        }
        const close = std.mem.indexOfScalarPos(u8, template, index, '}') orelse {
            try message.append(allocator, template[index]);
            index += 1;
            continue;
        };
        const placeholder = template[index + 1 .. close];
        try message.appendSlice(allocator, if (std.mem.indexOfScalar(u8, placeholder, 'd')) |_| "7" else "probe");
        index = close + 1;
    }
    return message.toOwnedSlice(allocator);
}
