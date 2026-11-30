const std = @import("std");
const ts = @import("../lang/ts.zig");
const tokens_mod = @import("tokens.zig");
const ir = @import("../ir.zig");
const typemodel = @import("../lang/typemodel.zig");

const Token = tokens_mod.Token;

/// the question every rule that names a `.config.ts` as a destination answers before it speaks:
/// would this file's own vocabulary fill one
///
/// two facts answer it: what the file would hand a config, which `entries` counts, and whether
/// the run already holds a config beside it, which `siblingConfigExists` finds. `earnsConfig`
/// is the pair in the form the rules ask it, and `justifiesConfig` is the same verdict for a
/// rule that reads the two facts off the file's own contribution rather than off its tokens
/// how many entries a `.config.ts` has to hold before the file that would fill it earns
/// having one
///
/// a config of three entries is indirection around three constants a reader finds faster
/// where they are used, so the rules that name a config as the destination make work for
/// nobody at that size
///
/// four rather than five, so no count is left unstated: three and below is a throwaway and
/// four is already a set with a vocabulary. this is the bar the ENTRY count is read against
/// rather than the bare size of a file, and `entries` is what counts
const minimum_config_entries: u32 = 4;

/// the suffix a config file carries, which is the declaration module's suffix with `config`
/// in front of it
const config_suffix = ".config.ts";

/// the suffix the file a config declares values for carries
const module_suffix = ".ts";

/// Entries are enum members, literal const-object members, and other strings.
/// Object keys and values count together as one member.
///
/// an enum MEMBER is the entry rather than the literal it assigns, which is what makes
/// `NotFound = "not-found"` one entry rather than two: the member is the name a consumer
/// references and the literal is part of the member's own declaration
///
/// a string outside an enum is an entry whether or not it reads as a sentence, because a
/// config holds the ids, the slugs, the routes and the copy alike, and a sentence is a string
/// like any other here
///
/// an unexported enum counts like an exported one: the question is what the file's vocabulary
/// weighs, not what a consumer can reach today, and a nested enum is the same vocabulary
pub fn entries(tokens: []const Token, source: []const u8, module: ?*const ir.Module) u32 {
    var count: u32 = 0;
    var index: usize = 0;
    while (index < tokens.len) {
        if (tokens[index].isWord("enum")) {
            if (enumBody(tokens, index)) |body| {
                count += memberCount(tokens, body.open, body.close);
                // the body is skipped whole, which is the second half of counting a member
                // rather than its literal: the scan resumes past the closing brace, so no
                // literal inside reaches the count below
                index = body.close + 1;
                continue;
            }
        }
        if (tokens_mod.literalSite(tokens, source, index) != null) count += 1;
        index += 1;
    }
    if (module) |tree| {
        var objects = ConstantObjects{ .module = tree, .tokens = tokens, .source = source, .top_level_only = false };
        while (objects.next()) |object| {
            // Replace this binding's annotation, quoted keys and values with its member count.
            var cursor = object.name;
            while (cursor < object.end) : (cursor += 1) {
                if (tokens_mod.literalSite(tokens, source, cursor) != null) count -= 1;
            }
            count += object.members;
        }
    }
    return count;
}

/// whether a `.config.ts` is the right destination for a file: it would hold enough entries to
/// earn one, or the surface already holds a config beside the file, which is the case where
/// nothing new is created and the vocabulary belongs with its siblings whatever it weighs
///
/// the second half is why this is not a plain count: the rule that moves an enum into a config
/// is about placing what the surface already has, and a config that already exists is the
/// resting place for it
pub fn justifiesConfig(entry_count: u32, sibling_exists: bool) bool {
    return sibling_exists or entry_count >= minimum_config_entries;
}

/// whether the file at `path` earns the config a rule would move its vocabulary into, which is
/// the whole question its two halves answer: what the file weighs, and whether the run holds
/// its own `.config.ts` already
///
/// the three rules that name a config as a destination ask it here rather than restating the
/// pair, so a change to what earns a config reaches all three at once
pub fn earnsConfig(tokens: []const Token, source: []const u8, module: ?*const ir.Module, run_paths: []const []const u8, path: []const u8) bool {
    return justifiesConfig(entries(tokens, source, module), siblingConfigExists(run_paths, path));
}

/// whether the run holds the `.config.ts` that sits beside `path`
///
/// the pair is found by STEM rather than by directory, which is the convention every config
/// rule already reads: `afk.service.ts` and `afk.service.config.ts` are one surface, so a
/// neighbour's config declares nothing for this file and is no destination for it
pub fn siblingConfigExists(paths: []const []const u8, path: []const u8) bool {
    if (!std.mem.endsWith(u8, path, module_suffix)) return false;
    const stem = path[0 .. path.len - module_suffix.len];

    for (paths) |candidate| {
        // the length pins the pair to one file name, so the two prefix and suffix tests are
        // what remains of the comparison
        if (candidate.len != stem.len + config_suffix.len) continue;
        if (!std.mem.startsWith(u8, candidate, stem)) continue;
        if (!std.mem.endsWith(u8, candidate, config_suffix)) continue;
        return true;
    }
    return false;
}

/// A named const with a flat primitive object, made literal by assertion or freeze.
pub const ConstantObject = struct {
    name: usize,
    open: usize,
    close: usize,
    end: usize,
    members: u32,
    declaration: ir.NodeIndex = ir.none,
};

/// Named bindings and initializer extents come from the parser, not punctuation searches.
pub const ConstantObjects = struct {
    module: *const ir.Module,
    tokens: []const Token,
    source: []const u8,
    top_level_only: bool = true,
    cursor: usize = 0,

    pub fn next(self: *ConstantObjects) ?ConstantObject {
        while (self.cursor < self.module.nodes.items.len) {
            const binding: ir.NodeIndex = @intCast(self.cursor);
            self.cursor += 1;
            if (self.module.kindOf(binding) != .identifier or self.module.nodeOf(binding).binding != .variable) continue;
            const declaration = self.module.parentOf(binding) orelse continue;
            if (self.module.kindOf(declaration) != .variable_decl or self.module.nodeOf(declaration).decl_kind != .@"const") continue;
            if (self.top_level_only) {
                const parent = self.module.parentOf(declaration) orelse continue;
                if (parent != self.module.root and
                    (self.module.kindOf(parent) != .export_decl or self.module.parentOf(parent) != self.module.root)) continue;
            }
            const initializer = self.module.nextSiblingOf(binding) orelse continue;
            // A missing initializer leaves the next binding here instead.
            if (self.module.kindOf(initializer) == .identifier and self.module.nodeOf(initializer).binding == .variable) continue;
            const name = typemodel.tokenAtOrAfter(self.tokens, self.module.spanOf(binding).start);
            const span = initializerSpan(self.module, initializer);
            const start = typemodel.tokenAtOrAfter(self.tokens, span.start);
            const end = typemodel.tokenAtOrAfter(self.tokens, span.end);
            var object = constantObject(self.tokens, self.source, name, start, end) orelse continue;
            object.declaration = declaration;
            return object;
        }
        return null;
    }
};

fn initializerSpan(module: *const ir.Module, index: ir.NodeIndex) ir.Span {
    var span = module.spanOf(index);
    var child = module.firstChildOf(index);
    while (child) |current| : (child = module.nextSiblingOf(current)) {
        const operand = initializerSpan(module, current);
        span.start = @min(span.start, operand.start);
        span.end = @max(span.end, operand.end);
    }
    return span;
}

pub const ConstantMember = struct {
    key: usize,
    value: usize,
    end: usize,
};

/// Read only complete literal vocabularies; mixed objects have no inferred owners.
pub fn constantObject(tokens: []const Token, source: []const u8, name: usize, start: usize, limit: usize) ?ConstantObject {
    if (name >= tokens.len or start >= limit or limit > tokens.len) return null;
    var open = start;
    const frozen = tokens[open].isWord("Object");
    if (frozen) {
        if (open + 4 >= limit or !tokens[open + 1].isPunct(".") or
            !tokens[open + 2].isWord("freeze") or !tokens[open + 3].isPunct("(")) return null;
        open += 4;
    }
    if (!tokens[open].isPunct("{")) return null;
    const close = tokens_mod.matchingBracket(tokens[0..limit], open) orelse return null;
    var end = close + 1;
    if (end < limit and tokens[end].isWord("as")) {
        if (end + 1 >= limit or !tokens[end + 1].isWord("const")) return null;
        end += 2;
    } else if (!frozen) return null;
    if (frozen) {
        if (end >= limit or !tokens[end].isPunct(")")) return null;
        end += 1;
    }
    if (end != limit) return null;

    var members: u32 = 0;
    var cursor = open + 1;
    while (cursor < close) {
        const member = constantMember(tokens, source, cursor, close) orelse return null;
        members += 1;
        cursor = member.end;
        if (cursor < close) cursor += 1;
    }
    if (members == 0) return null;
    return .{ .name = name, .open = open, .close = close, .end = end, .members = members };
}

/// The end is the member separator or closing brace, not part of its value.
pub fn constantMember(tokens: []const Token, source: []const u8, start: usize, close: usize) ?ConstantMember {
    if (start + 2 >= close) return null;
    if (tokens[start].kind != .word and tokens[start].kind != .string and tokens[start].kind != .number) return null;
    if (!tokens[start + 1].isPunct(":")) return null;
    const value = start + 2;
    var end = value + 1;
    if (tokens_mod.literalSite(tokens, source, value) != null) {
        if (tokens[value].kind == .template) end += 1;
    } else if (tokens[value].kind == .number or tokens[value].isWord("true") or
        tokens[value].isWord("false") or tokens[value].isWord("null"))
    {
        // These primitives contribute one entry even without a string value.
    } else if ((tokens[value].isPunct("-") or tokens[value].isPunct("+")) and
        end < close and tokens[end].kind == .number)
    {
        end += 1;
    } else return null;
    if (end != close and !tokens[end].isPunct(",")) return null;
    return .{ .key = start, .value = value, .end = end };
}

const EnumBody = struct {
    open: usize,
    close: usize,
};

/// the braces of the enum a `enum` keyword opens, or null when the keyword opens none
///
/// a reader that walks the tokens finds the keyword wherever it stands, a `declare module`
/// block included, which the tree cannot do: the front-end models `enum` as one childless
/// declaration, so a member is only ever a token
///
/// `enum` is reserved and can never be a name, but a property KEY may spell it: `{ enum: 1 }`,
/// `{ enum }` and `shape.enum` are all legal JavaScript, and the name the declaration carries
/// is always the next token, so a keyword followed by anything else opens no body
fn enumBody(tokens: []const Token, keyword: usize) ?EnumBody {
    const name = keyword + 1;
    if (name >= tokens.len or tokens[name].kind != .word) return null;
    const open = tokens_mod.nextPunct(tokens, name + 1, "{") orelse return null;
    const close = tokens_mod.matchingBracket(tokens, open) orelse return null;
    return .{ .open = open, .close = close };
}

/// how many members an enum body declares: one per run of tokens the commas and semicolons at
/// the body's own depth separate
///
/// the depth is what keeps a call's or an object's own comma from splitting a member in two:
/// `X = pick("a", "b")` is one member to TypeScript, and a split at the nested comma would read
/// a member no declaration holds
fn memberCount(tokens: []const Token, open: usize, close: usize) u32 {
    var count: u32 = 0;
    var depth: usize = 0;
    var member_start = open + 1;
    var index = open + 1;
    while (index < close) : (index += 1) {
        const token = tokens[index];
        if (token.kind != .punct) continue;
        if (opensBracket(token)) {
            depth += 1;
            continue;
        }
        if (closesBracket(token)) {
            if (depth > 0) depth -= 1;
            continue;
        }
        if (depth != 0) continue;
        if (!separatesMembers(token)) continue;
        if (index > member_start) count += 1;
        member_start = index + 1;
    }
    // the run after the last separator, which is empty when the body closes on one
    if (close > member_start) count += 1;
    return count;
}

fn opensBracket(token: Token) bool {
    return token.isPunct("(") or token.isPunct("[") or token.isPunct("{");
}

fn closesBracket(token: Token) bool {
    return token.isPunct(")") or token.isPunct("]") or token.isPunct("}");
}

/// whether the punctuation `text` separates two members of an enum body. TypeScript builds
/// `node.members` from either a comma or a semicolon, and a semicolon is a parse error the
/// compiler recovers from with both members intact, so both spell a boundary
fn separatesMembers(token: Token) bool {
    return token.isPunct(",") or token.isPunct(";");
}

fn expectWeight(expected: u32, source: []const u8) !void {
    const allocator = std.testing.allocator;
    var number_line: u32 = 1;
    const lexed = try ts.tokenizeAll(allocator, source, &number_line);
    defer {
        allocator.free(lexed.tokens);
        allocator.free(lexed.jsx_names);
    }
    var module = try ts.parseTokens(allocator, source, lexed.tokens);
    defer module.deinit();
    try std.testing.expectEqual(expected, entries(lexed.tokens, source, &module));
}

test "the weight is an enum's members plus the string literals outside its body" {
    try expectWeight(4,
        \\export enum Reason {
        \\  NotFound = "not-found",
        \\  Gone = "gone",
        \\}
        \\
        \\export const heading = "Now playing.";
        \\export const footer = `Nothing else.`;
        \\
    );
}

test "an enum's own member separators are read, and its members' literals are not counted twice" {
    // one member, a trailing comma, and a semicolon boundary
    try expectWeight(1, "export enum Only { Gone = \"gone\", }");
    try expectWeight(2, "export enum Pair { Gone = \"gone\"; Back = \"back\" }");
    // a nested comma inside a member's own call is no boundary: two members, not three
    try expectWeight(2, "export enum Called { One = pick(\"a\", \"b\"), Two = \"two\" }");
    // a `const enum` is read like any other declaration, and a `declare module` block's
    // own specifier is a string outside an enum body, so it counts beside the member
    try expectWeight(1, "export const enum Fast { Gone = \"gone\" }");
    try expectWeight(2, "declare module \"remote\" { export enum Nested { Gone = \"gone\" } }");
    // an empty body declares no member
    try expectWeight(0, "export enum Empty {}");
}

test "a literal outside an enum is an entry, and the two shapes that are no literal are not" {
    try expectWeight(1, "export const id = \"not-found\";");
    try expectWeight(1, "export const whole = `Nothing else.`;");
    // a number is no config value, and a template that holds a substitution is no
    // `StringLiteralLike`, so neither is an entry
    try expectWeight(0, "export const limit = 42;");
    try expectWeight(0, "export const split = `and ${count} more`;");
}

test "a property key spelled `enum` opens no body, so the block after it is read as it stands" {
    // `enum` is reserved and can never be a name, but a property key may spell it. a scan that
    // followed the keyword here would read `pick`'s body as an enum body and count its one
    // statement as a member of a declaration this file does not have
    try expectWeight(0,
        \\export const option = { enum: true };
        \\export function pick() {
        \\  const { first, second } = source;
        \\}
        \\
    );
}

test "constant object weight counts primitive members once including quoted keys" {
    try expectWeight(3, "export const Status = { 'Active': 'active', 'Count': 2, 'Enabled': true } as const;");
    try expectWeight(4, "export const Status = { 'Active': 'active', 'Count': 2, 'Enabled': true, 'Off': false } as const;");
    try expectWeight(4, "export const Status = Object.freeze({ 'Active': 'active', 'Count': 2, 'Enabled': true, 'Off': false } as const);");
    try expectWeight(3, "export const Status = Object.freeze({ 'Active': 'active', 'Count': 2, 'Enabled': true });");
    try expectWeight(4, "export const Status = Object.freeze({ 'Active': 'active', 'Count': 2, 'Enabled': true, 'Off': false }); export type Status = typeof Status[keyof typeof Status];");
    try expectWeight(5, "const Status = { A: `a`, B: -2, C: true, D: false } as const; const heading = 'Heading';");
    try expectWeight(3, "const Status = { A: 'a' } as const; enum Old { B = 'b' } const heading = 'Heading';");
    try expectWeight(3, "export const Status = Object.freeze({ A: 'a', B: 2, C: true } as const); export type Status = typeof Status[keyof typeof Status];");
    try expectWeight(4, "export const Status = Object.freeze({ A: 'a', B: 2, C: true, D: false } as const); export type Status = typeof Status[keyof typeof Status];");
}

test "const binding discovery counts typed and later vocabularies once" {
    try expectWeight(4, "export const n = 0, V = {A:'a',B:'b',C:'c',D:'d'} as const;");
    try expectWeight(4, "export const n = pick<Left, Right>(0), V = {A:1,B:2,C:true,D:false} as const;");
    try expectWeight(4, "export const V = {A:1,B:true} as const, W = Object.freeze({C:2,D:false});");
    try expectWeight(1, "export const V: {readonly A:'a'} = {A:'a'} as const;");
    try expectWeight(1, "export const V: Readonly<{readonly A:'a'}> = Object.freeze({A:'a'} as const);");
    try expectWeight(1, "export const V: Readonly<{readonly A:'a'}> = Object.freeze({A:'a'});");
    try expectWeight(3, "export const n = 0, V: Readonly<{A:'a', B:2, C:true}> = Object.freeze({A:'a',B:2,C:true}); export type V = typeof V[keyof typeof V];");
}

test "constant object recognition rejects nested dynamic and expression initializers" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{
        "const Status = { A: { B: 'b' } } as const;",
        "const Status = { A: pick('a') } as const;",
        "const Status = { ...Other, A: 'a' } as const;",
        "const Status = { [key]: 'a' } as const;",
        "const Status = { A: 'a' + suffix } as const;",
        "const Status = { A: `a${suffix}` } as const;",
        "const Status = { A: 'a' } as const || other;",
        "const Status = Object.freeze({ A: 'a' } as const, other);",
        "const Status = Object.freeze({ A: pick('a') });",
        "const Status = Object.freeze(['a', 'b']);",
        "const Status = Object.freeze(['a', 'b'] as const);",
        "const Status = ['a', 'b'] as const;",
        "const Status = { A: 'a' };",
        "const Status = () => ({ A: 'a' } as const);",
    }) |source| {
        var line: u32 = 1;
        const lexed = try ts.tokenizeAll(allocator, source, &line);
        defer {
            allocator.free(lexed.tokens);
            allocator.free(lexed.jsx_names);
        }
        var module = try ts.parseTokens(allocator, source, lexed.tokens);
        defer module.deinit();
        var objects = ConstantObjects{ .module = &module, .tokens = lexed.tokens, .source = source };
        try std.testing.expect(objects.next() == null);
    }
}

test "a config is justified at four entries, or beside a config the run already holds" {
    try std.testing.expect(!justifiesConfig(3, false));
    try std.testing.expect(justifiesConfig(4, false));
    try std.testing.expect(justifiesConfig(0, true));
}

test "the sibling is found by stem, so a neighbour's config is no destination" {
    const paths = [_][]const u8{
        "src/commands/music.command.ts",
        "src/commands/music.command.config.ts",
        "src/commands/other.command.ts",
    };
    try std.testing.expect(siblingConfigExists(&paths, "src/commands/music.command.ts"));
    try std.testing.expect(!siblingConfigExists(&paths, "src/commands/other.command.ts"));
    // a config one directory down declares another surface's values
    try std.testing.expect(!siblingConfigExists(&paths, "src/tasks/music.command.ts"));
    // a path with no module suffix has no config beside it to find
    try std.testing.expect(!siblingConfigExists(&paths, "src/commands/README.md"));
    // a config is no module with a config of its own
    try std.testing.expect(!siblingConfigExists(&paths, "src/commands/music.command.config.ts"));
}
