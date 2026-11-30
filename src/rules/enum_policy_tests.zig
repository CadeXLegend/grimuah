const std = @import("std");
const config = @import("../config.zig");
const engine = @import("../engine.zig");
const root = @import("../rules.zig");
const ts = @import("../lang/ts.zig");

const retired = [_][]const u8{ "as-const", "literal-union-enum", "enum-placement" };

fn isRetired(name: []const u8) bool {
    for (retired) |id| {
        if (std.mem.eql(u8, id, name)) return true;
    }
    return false;
}

fn policyConfig(toggles: *[root.all.len]config.RuleToggle, old_enabled: bool, enum_enabled: bool) config.Config {
    for (root.all, 0..) |rule, i| {
        toggles[i] = .{
            .name = rule.name,
            .enabled = if (isRetired(rule.name)) old_enabled else std.mem.eql(u8, rule.name, "enum-declaration") and enum_enabled,
        };
    }
    return .{
        .surfaces = &.{},
        .layers = .{ .cosmetic = true, .structural = true, .resilience = true, .behavioural = true },
        .rules = .{ .entries = toggles },
    };
}

fn expectLines(cfg: *config.Config, path: []const u8, source: []const u8, expected: []const u32) !void {
    try std.testing.expect(root.resolveToggles(cfg) == null);
    const findings = try engine.runSources(std.testing.allocator, cfg, &.{.{ .path = path, .content = source }}, false);
    defer engine.freeFindings(std.testing.allocator, findings);
    try std.testing.expectEqual(expected.len, findings.len);
    for (expected, findings) |line, finding| {
        try std.testing.expectEqual(line, finding.line);
        try std.testing.expectEqualStrings(root.enum_declaration, finding.message);
        try std.testing.expectEqualStrings("resilience", finding.layer);
        try std.testing.expectEqual(root.Severity.err, finding.severity);
    }
}

fn expectEnums(path: []const u8, source: []const u8, expected: []const u32) !void {
    var toggles: [root.all.len]config.RuleToggle = undefined;
    var cfg = policyConfig(&toggles, true, true);
    try expectLines(&cfg, path, source, expected);
}

test "enum policy rejects ordinary, const, exported and nested executable declarations" {
    const source =
        \\enum Local { A }
        \\const enum Folded { A = 1 }
        \\export enum Public { A = "a" }
        \\export const enum ExportedFolded { A }
        \\namespace Runtime {
        \\  export enum Inner { A }
        \\  namespace Deeper { const enum Deep { A } }
        \\}
        \\function run() { enum FunctionLocal { A } }
        \\{ const enum BlockLocal { A } }
        \\const task = () => { enum ArrowLocal { A } };
    ;
    for ([_][]const u8{ "probe.ts", "probe.service.ts", "probe.config.ts", "probe.mts", "probe.cts", "probe.tsx" }) |path| {
        try expectEnums(path, source, &.{ 1, 2, 3, 4, 6, 7, 9, 10, 11 });
    }
}

test "enum policy handles split keywords and comments at the enum keyword line" {
    const source =
        \\export
        \\const
        \\/* declaration */ enum
        \\Split
        \\{
        \\  A,
        \\}
        \\enum /* between */ Plain /* name */ { A }
    ;
    try expectEnums("probe.ts", source, &.{ 3, 8 });
}

test "enum policy ignores declaration files for all native TypeScript extensions" {
    for ([_][]const u8{ "probe.d.ts", "probe.d.mts", "probe.d.cts" }) |path| {
        try expectEnums(path, "enum External { A }\nexport const enum Folded { A }", &.{});
    }
    try expectEnums("probe.d.ts/real.ts", "enum Executable { A }", &.{1});
}

test "enum policy skips ambient enums and complete namespace module and global bodies" {
    const source =
        \\declare enum External { A }
        \\export declare const enum Folded { A }
        \\declare namespace Ambient {
        \\  enum Inner { A }
        \\  export namespace Nested { const enum Deep { A } }
        \\}
        \\export declare namespace Qualified.Name { enum Inner { A } }
        \\declare module "external" { export enum Value { A } }
        \\declare module Legacy.Nested { const enum Value { A } }
        \\declare global { namespace Shared { enum Value { A } } }
        \\declare
        \\namespace Split { enum Inner { A } }
        \\enum AfterAmbient { A }
        \\namespace Executable {
        \\  declare enum AmbientMember { A }
        \\  export const enum RuntimeMember { A }
        \\}
        \\declare module "bodyless";
        \\enum AfterBodyless { A }
    ;
    try expectEnums("probe.ts", source, &.{ 13, 16, 19 });
}

test "enum policy ignores text regex property names and method names but reads their executable bodies" {
    const source =
        \\// enum Comment { A }
        \\/* const enum Comment { A } */
        \\const quoted = "enum StringValue { A }";
        \\const single = 'const enum StringValue { A }';
        \\const template = `enum Text { A } ${1} const enum MoreText { A }`;
        \\const regex = /enum RegexValue { A }/;
        \\const object = { enum: 1, declare: 2, namespace: 3, module: 4, global: 5,
        \\  enum() {}, get enum() { return 1; }, set enum(value) {},
        \\  ["enum"]() {}, declare() {}, namespace() {},
        \\};
        \\object.enum; object?.enum; object["enum"];
        \\class Reader { enum() {} declare() {} static enum = 1; }
        \\type Shape = { readonly enum: string; enum(): void };
        \\const executable = { enum() { enum InsideMethod { A } } };
        \\const interpolation = `${(() => { const enum InsideTemplate { A }; return InsideTemplate.A; })()}`;
        \\class Nested { enum() { enum InsideClassMethod { A } } }
    ;
    try expectEnums("probe.ts", source, &.{ 14, 15, 16 });
}

test "enum policy ignores regex text after control-flow conditions without swallowing division" {
    for ([_][]const u8{
        "if (ready) /enum Control { A }/.test(value);",
        "if (nested(ready)) /enum Control { A }/.test(value);",
        "while (ready) /enum Control { A }/.test(value);",
        "for (const item of items) /enum Control { A }/.test(item);",
        "for await (const item of items) /enum Control { A }/.test(item);",
    }) |source| try expectEnums("probe.ts", source, &.{});
    for ([_][]const u8{
        "const quotient = object.if(value) / divisor; enum AfterDivision { A }",
        "const quotient = object?.if(value) / divisor; enum AfterDivision { A }",
        "const quotient = calculate(value) / divisor; enum AfterDivision { A }",
        "const quotient = (value) / divisor; enum AfterDivision { A }",
    }) |source| try expectEnums("probe.ts", source, &.{1});
}

fn expectLexicalGoals(source: []const u8, regex_count: usize, division_count: usize, enum_lines: []const u32) !void {
    errdefer std.debug.print("lexical goal source: {s}\n", .{source});
    var lines: u32 = 1;
    const tokens = try ts.tokenize(std.testing.allocator, source, &lines);
    defer std.testing.allocator.free(tokens);
    var regexes: usize = 0;
    var divisions: usize = 0;
    for (tokens) |token| {
        if (token.kind == .regex) regexes += 1;
        if (token.isPunct("/")) divisions += 1;
    }
    try std.testing.expectEqual(regex_count, regexes);
    try std.testing.expectEqual(division_count, divisions);
    try expectEnums("probe.ts", source, enum_lines);
}

test "enum policy block lexical goals allow regex after condition and statement blocks" {
    for ([_][]const u8{ "if (true) {} /enum Fake {1}/.test(\"\");", "if (ready) { nested({ value: 1 }); } /enum Fake { A }/.test(value);", "if (ready) {} else {} /enum Fake { A }/.test(value);", "while (ready) {} /enum Fake { A }/.test(value);", "for (const value of values) {} /enum Fake { A }/.test(value);", "switch (value) { default: break; } /enum Fake { A }/.test(value);", "{ const object = {}; } /enum Fake { A }/.test(value);", "label: {} /enum Fake { A }/.test(value);", "switch (value) { case 'x': {} /enum Fake { A }/.test(value); }", "switch (value) { case lookup(value): {} /enum Fake { A }/.test(value); }", "switch (value) { default: {} /enum Fake { A }/.test(value); }" }) |source| try expectLexicalGoals(source, 1, 0, &.{});
}

test "enum policy block lexical goals allow regex after try catch and finally blocks" {
    for ([_][]const u8{
        "try {} catch (error) {} /enum Fake { A }/.test(value);",
        "try {} catch {} /enum Fake { A }/.test(value);",
        "try {} finally {} /enum Fake { A }/.test(value);",
        "try {} catch (error) {} finally {} /enum Fake { A }/.test(value);",
        "try { if (ready) {} /enum Fake { A }/.test(value); } catch {}",
    }) |source| try expectLexicalGoals(source, 1, 0, &.{});
}

test "enum policy block lexical goals allow regex after function declaration blocks" {
    for ([_][]const u8{
        "function run() {} /enum Fake { A }/.test(value);",
        "function run(): void {} /enum Fake { A }/.test(value);",
        "function run<T = string>(): void {} /enum Fake { A }/.test(value);",
        "function run<T extends Map<string, Array<number>> = Map<string, Array<number>>>(): void {} /enum Fake { A }/.test(value);",
        "function run(): { value: number } { return { value: 1 }; } /enum Fake { A }/.test(value);",
        "class Worker { run() {} } /enum Fake { A }/.test(value);",
        "namespace Runtime { const value = {}; } /enum Fake { A }/.test(value);",
        "async function run() {} /enum Fake { A }/.test(value);",
        "function* run() {} /enum Fake { A }/.test(value);",
        "export function run() {} /enum Fake { A }/.test(value);",
        "export default function () {} /enum Fake { A }/.test(value);",
        "function outer() { function inner() {} /enum Fake { A }/.test(value); }",
    }) |source| try expectLexicalGoals(source, 1, 0, &.{});
}

test "enum policy block lexical goals preserve division and subsequent real enums in expression contexts" {
    for ([_][]const u8{
        "const ratio = {} / divisor; enum Real { A }",
        "const ratio = { nested: {} } / divisor; enum Real { A }",
        "const ratio = { method() {} } / divisor; enum Real { A }",
        "const ratio = ({}) / divisor; enum Real { A }",
        "const ratio = function () {} / divisor; enum Real { A }",
        "const ratio = function named() {} / divisor; enum Real { A }",
        "const ratio = async function () {} / divisor; enum Real { A }",
        "const ratio = function* named() {} / divisor; enum Real { A }",
        "const ratio = (function () {}) / divisor; enum Real { A }",
        "const ratio = (() => {}) / divisor; enum Real { A }",
        "const ratio = class {} / divisor; enum Real { A }",
        "const ratio = class Named {} / divisor; enum Real { A }",
        "const ratio = function named<T = string>(): void {} / divisor; enum Real { A }",
        "const ratio = function named(): { value: number } { return { value: 1 }; } / divisor; enum Real { A }",
        "const ratio = { enum: {} } / divisor; enum Real { A }",
        "const ratio = condition ? {} : {} / divisor; enum Real { A }",
        "const ratio = condition ? {} : other ? {} : {} / divisor; enum Real { A }",
        "function run() { return condition ? {} : {} / divisor; } enum Real { A }",
        "const object = { value: {} / divisor }; enum Real { A }",
    }) |source| try expectLexicalGoals(source, 0, 1, &.{1});
    for ([_][]const u8{
        "const ratio = (() => { if (ready) {} /enum Fake { A }/.test(value); })() / divisor; enum Real { A }",
        "const ratio = { method() { if (ready) {} /enum Fake { A }/.test(value); } } / divisor; enum Real { A }",
        "const ratio = function named() { label: {} /enum Fake { A }/.test(value); } / divisor; enum Real { A }",
    }) |source| try expectLexicalGoals(source, 1, 1, &.{1});
}

test "enum policy ignores JSX text and attributes while reading template interpolation" {
    const source =
        \\const view = <pre title="enum Attribute { A }">enum State {value}</pre>;
        \\const plain = `enum State { A }`;
        \\const executable = `${(() => { enum Inner { A }; return Inner.A; })()}`;
        \\const nested = `enum Text { A } ${`enum MoreText { A } ${(() => { enum Deep { A }; return Deep.A; })()}`}`;
        \\enum AfterJsxAndTemplates { A }
    ;
    try expectEnums("probe.tsx", source, &.{ 3, 4, 5 });
}

test "enum policy allows const objects frozen objects and type-only literal unions" {
    const source =
        \\export const State = { Ready: "ready", Done: "done" } as const;
        \\export type State = typeof State[keyof typeof State];
        \\export const Frozen = Object.freeze({ Ready: "ready", Done: "done" } as const);
        \\export type Frozen = typeof Frozen[keyof typeof Frozen];
        \\export type Union = "ready" | "done";
        \\export type Nested = { readonly state: "ready" | "done" };
        \\export const state: "ready" | "done" = "ready";
        \\export function use(state: "ready" | "done"): "ready" | "done" { return state; }
    ;
    try expectEnums("probe.service.ts", source, &.{});
}

test "enum policy keeps retired toggles and exemptions loadable without controlling the new ban" {
    const raw =
        \\{"surfaces":[],"layers":{"cosmetic":false,"structural":false,"resilience":true,"behavioural":false},
        \\ "rules":{"as-const":false,"literal-union-enum":true,"enum-placement":false},
        \\ "exemptions":[
        \\  {"rule":"as-const","paths":["probe.ts"],"reason":"Legacy consumer"},
        \\  {"rule":"literal-union-enum","paths":["probe.ts"],"reason":"Legacy consumer"},
        \\  {"rule":"enum-placement","paths":["probe.ts"],"reason":"Legacy consumer"}]}
    ;
    const parsed = try std.json.parseFromSlice(config.Config, std.testing.allocator, raw, .{});
    defer parsed.deinit();
    var loaded = parsed.value;
    try std.testing.expect(root.resolveToggles(&loaded) == null);

    for ([_]bool{ false, true }) |old_enabled| {
        var toggles: [root.all.len]config.RuleToggle = undefined;
        var cfg = policyConfig(&toggles, old_enabled, true);
        cfg.exemptions = parsed.value.exemptions;
        try expectLines(&cfg, "probe.ts", "enum A { X }\nconst enum B { X }", &.{ 1, 2 });
        cfg = policyConfig(&toggles, old_enabled, false);
        try expectLines(&cfg, "probe.ts", "enum A { X }\nconst C = { X: 1 } as const;\ntype U = 'a' | 'b';", &.{});
    }
}

test "enum policy registers an independent error and the integration warning with deprecated compatibility schema entries" {
    const schema = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, @embedFile("../architecture.schema.json"), .{});
    defer schema.deinit();
    const entries = schema.value.object.get("properties").?.object.get("rules").?.object.get("properties").?.object;
    var enum_found = false;
    var placement_found = false;
    for (root.all) |rule| {
        if (isRetired(rule.name)) {
            const entry = entries.get(rule.name).?.object;
            try std.testing.expect(entry.get("deprecated").?.bool);
            try std.testing.expect(std.mem.indexOf(u8, entry.get("description").?.string, "no-op") != null);
        }
        if (std.mem.eql(u8, rule.name, "enum-declaration")) {
            enum_found = true;
            try std.testing.expectEqual(root.Severity.err, rule.severity);
            try std.testing.expectEqual(root.Layer.resilience, rule.layer);
            try std.testing.expect(!rule.oracle);
        }
        if (std.mem.eql(u8, rule.name, "constant-object-placement")) {
            placement_found = true;
            try std.testing.expectEqual(root.Severity.warn, rule.severity);
            try std.testing.expectEqual(root.Layer.structural, rule.layer);
            try std.testing.expectEqual(root.Syntax.ir, rule.syntax);
            try std.testing.expect(!rule.oracle);
            try std.testing.expectEqualStrings(root.constant_object_placement, rule.message);
        }
    }
    try std.testing.expect(enum_found and placement_found);
}

test "enum policy respects only its own exemption and layer toggle" {
    var toggles: [root.all.len]config.RuleToggle = undefined;
    var cfg = policyConfig(&toggles, true, true);
    cfg.exemptions = &.{.{ .rule = "enum-declaration", .paths = &.{"probe.ts"}, .reason = "External boundary" }};
    try expectLines(&cfg, "probe.ts", "enum A { X }", &.{});
    try expectLines(&cfg, "other.ts", "enum A { X }", &.{1});
    cfg.layers.resilience = false;
    try expectLines(&cfg, "other.ts", "enum A { X }", &.{});
}
