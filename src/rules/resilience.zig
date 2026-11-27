const std = @import("std");
const root = @import("../rules.zig");
const tokens_mod = @import("tokens.zig");
const ir = @import("../ir.zig");
const naming = @import("naming.zig");
const typemodel = @import("../lang/typemodel.zig");

const Token = tokens_mod.Token;

/// `` `null` `` matches the literal keyword anywhere in code, including property
/// names (`o.null`, `{ null: 1 }`) and type positions (`| null`). strings,
/// templates text and comments never match
///
/// this stays on the token stream on purpose: the tree models no type positions
/// and no property names, so a tree version would silently stop reporting
/// `const x: null = null` and `{ null: 1 }`
pub fn checkNullLiteral(context: *const root.Context) !void {
    for (context.tokens) |token| {
        if (token.kind != .word) continue;
        if (!std.mem.eql(u8, token.text, "null")) continue;
        try context.report(token.line, .resilience, root.null_literal, context.rule.?.severity);
    }
}

/// `` `undefined` `` matches the literal keyword anywhere in code, including
/// property names (`o.undefined`) and type positions (`| undefined`). strings,
/// template text and comments never match, so it reads the token stream for the
/// same reason the `null` rule beside it does
///
/// the pattern grimuah ships is the one exemption: `<rootLib>/outcome.ts` has to
/// name `undefined` to lift one into an Outcome, and every other mention is the
/// ad-hoc absence check the pattern replaces
pub fn checkUndefinedLiteral(context: *const root.Context) !void {
    if (isShippedPattern(context)) return;
    for (context.tokens) |token| {
        if (token.kind != .word) continue;
        if (!std.mem.eql(u8, token.text, "undefined")) continue;
        try context.report(token.line, .resilience, root.undefined_literal, context.rule.?.severity);
    }
}

/// whether this file is the pattern grimuah ships, which is the only file allowed
/// to name `undefined`
///
/// the exemption is that one file rather than its surface: `lib` is a source root
/// like any other, so a project's own file there answers to every rule
fn isShippedPattern(context: *const root.Context) bool {
    const lib = context.cfg.rootLib;
    if (!lib.enabled) return false;
    // the walk hands the engine a path relative to the project root, without the
    // `./` the pre-pass prints
    const relative = if (std.mem.startsWith(u8, context.path, "./")) context.path[2..] else context.path;
    const directory = std.fs.path.dirname(relative) orelse return false;
    if (!std.mem.eql(u8, directory, lib.path)) return false;
    return std.mem.eql(u8, std.fs.path.basename(relative), "outcome.ts");
}

/// a `let` declaration. a `let` used as a name (`o.let`, `{ let: string }`) or
/// in a type position is not a declaration and produces no node, which is
/// exactly the condition the token rule tests for
pub fn checkLetDeclaration(context: *const root.Context) !void {
    const module = context.module orelse return;
    for (context.walk) |entry| {
        if (entry.kind != .variable_decl) continue;
        if (module.nodeOf(entry.index).decl_kind != .let) continue;
        try context.report(module.spanOf(entry.index).line, .resilience, root.let_decl, context.rule.?.severity);
    }
}

/// `switch ($expr) { ... }` -- a property or method named switch never parses as
/// a statement, so the node kind is the whole condition
pub fn checkSwitchStatement(context: *const root.Context) !void {
    const module = context.module orelse return;
    for (context.walk) |entry| {
        if (entry.kind != .switch_stmt) continue;
        try context.report(module.spanOf(entry.index).line, .resilience, root.switch_stmt, context.rule.?.severity);
    }
}

/// `for ($init; $cond; $update) { $body }` -- C-style only. for..of and for..in
/// carry their keyword in the node instead, and a non-block body is left alone,
/// which is what the token rule's "`{` right after the `)`" test means
pub fn checkImperativeFor(context: *const root.Context) !void {
    const module = context.module orelse return;
    for (context.walk) |entry| {
        const index = entry.index;
        if (entry.kind != .for_stmt) continue;
        if (!std.mem.eql(u8, module.nodeOf(index).operator, ";")) continue;
        const body = module.lastChildOf(index) orelse continue;
        if (module.kindOf(body) != .block) continue;
        try context.report(module.spanOf(index).line, .resilience, root.imperative_for, context.rule.?.severity);
    }
}

/// `` `$left == $right` ``. the tokeniser keeps `==` distinct from `===`/`!==`.
/// the tree records the operator on the binary node but not the operator's own
/// span, so the reported line would drift to the start of the left operand
pub fn checkDoubleEquals(context: *const root.Context) !void {
    for (context.tokens) |token| {
        if (token.kind != .punct) continue;
        if (!std.mem.eql(u8, token.text, "==")) continue;
        try context.report(token.line, .resilience, root.double_equals, context.rule.?.severity);
    }
}

/// `` `$expr as any` `` -- the cast names `any`, whether it stands alone
/// (`as any`), carries a collection (`as any[]`) or joins a union
/// (`as any | T`). the ban's message covers all three, and matching only the
/// bare form left the escape hatch one word wide. `: any` annotations and
/// `import type` clauses are not casts and stay out
pub fn checkAsAny(context: *const root.Context) !void {
    const tokens = context.tokens;
    for (tokens, 0..) |token, i| {
        if (!token.isWord("as")) continue;
        if (tokens_mod.inImportClause(tokens, i)) continue;
        if (i + 1 >= tokens.len or !tokens[i + 1].isWord("any")) continue;
        try context.report(token.line, .resilience, root.as_any, context.rule.?.severity);
    }
}

/// `` `$expr as $t1 as $t2` `` -- nested as-expressions with nothing between the
/// type and the next `as`. a parenthesis, comma or statement terminator ends the
/// search, which is why `(x as A) as B` and `f(x as A) as B` do not match
pub fn checkChainedCast(context: *const root.Context) !void {
    const tokens = context.tokens;
    for (tokens, 0..) |token, i| {
        if (!token.isWord("as")) continue;
        if (tokens_mod.inImportClause(tokens, i)) continue;
        if (tokens_mod.findAsEndingType(tokens, i + 1) == null) continue;
        try context.report(token.line, .resilience, root.chained_cast, context.rule.?.severity);
    }
}

/// `` `export { $names } from $module` `` and `` `export * from $module` ``,
/// which re-export code the file does not define. `export type { ... } from`
/// and a local `export { a }` stay silent. the star form is one word wide of
/// the `{ ... }` form and the ban's message covers it, so it is a match
pub fn checkReexport(context: *const root.Context) !void {
    const tokens = context.tokens;
    for (tokens, 0..) |token, i| {
        if (!token.isWord("export")) continue;
        if (tokens_mod.isMemberAccess(tokens, i)) continue;
        if (i + 1 >= tokens.len) continue;

        if (tokens[i + 1].isPunct("*")) {
            try context.report(token.line, .resilience, root.reexport, context.rule.?.severity);
            continue;
        }
        if (!tokens[i + 1].isPunct("{")) continue;

        const close = tokens_mod.matchingBracket(tokens, i + 1) orelse continue;
        if (close + 1 >= tokens.len or !tokens[close + 1].isWord("from")) continue;

        try context.report(token.line, .resilience, root.reexport, context.rule.?.severity);
    }
}

/// `` `const $name = { $members } as const` ``. a type annotation on the name
/// (`const X: T = { ... } as const`) does not match, a binding pattern
/// (`const { a } = { ... } as const`) does. the tree does not record the
/// annotation, so a tree version would start reporting the annotated form
pub fn checkAsConst(context: *const root.Context) !void {
    const tokens = context.tokens;
    for (tokens, 0..) |token, i| {
        if (!token.isWord("const")) continue;
        if (tokens_mod.isMemberAccess(tokens, i)) continue;

        const eq = tokens_mod.findDeclaratorEquals(tokens, i + 1) orelse continue;
        if (eq + 1 >= tokens.len or !tokens[eq + 1].isPunct("{")) continue;

        const obj_close = tokens_mod.matchingBracket(tokens, eq + 1) orelse continue;
        if (obj_close + 2 >= tokens.len) continue;
        if (!tokens[obj_close + 1].isWord("as")) continue;
        if (!tokens[obj_close + 2].isWord("const")) continue;

        try context.report(token.line, .resilience, root.as_const, context.rule.?.severity);
    }
}

/// `any` used as a type anywhere, which is the `as any` cast's sibling: the
/// annotation escape and the cast escape defeat the same check
///
/// a word is a type until it is a name, so three places are left alone: a member
/// access (`o.any`), an object or type-literal key (`{ any: 1 }`), and the tail
/// of the `as any` cast, which the ban beside this one reports. `any[]`,
/// `Array<any>`, `Promise<any>` and a return annotation all hold the word in
/// type position and are all reported, one finding per occurrence
///
/// this one stays on the token stream: the tree models a type only as an extent,
/// so a property key and a property's type look the same to it. the plugin era
/// reported `: any` and biome's recommended set owned it, and the native engine
/// then reported nothing at all for an annotation, which is the gap this closes
pub fn checkAnyType(context: *const root.Context) !void {
    const tokens = context.tokens;
    for (tokens, 0..) |token, i| {
        if (!token.isWord("any")) continue;
        if (tokens_mod.isMemberAccess(tokens, i)) continue;
        if (i > 0 and tokens[i - 1].isWord("as")) continue;
        if (i + 1 < tokens.len and tokens[i + 1].isPunct(":")) continue;
        try context.report(token.line, .resilience, root.any_type, context.rule.?.severity);
    }
}

/// a call that passes a bare `true` or `false`, one finding per argument
///
/// `true` and `false` parse as literals, and a call's children are its callee
/// followed by its arguments, so a boolean binding (`f(flag)`) and a boolean
/// inside an argument (`f({ flag: true })`) are both left alone, which is what
/// the rule means: the call site has to say which job it asked for
///
/// a constructor is not a call and its arguments are not this rule's business,
/// so the call `new` wraps is skipped
pub fn checkBooleanFlagArgument(context: *const root.Context) !void {
    const module = context.module orelse return;
    for (context.walk) |entry| {
        if (entry.kind != .call) continue;
        if (isConstructed(module, entry.index)) continue;

        const callee = module.firstChildOf(entry.index) orelse continue;
        var argument = module.nextSiblingOf(callee);
        while (argument) |current| : (argument = module.nextSiblingOf(current)) {
            if (module.kindOf(current) != .literal) continue;
            const text = module.nodeOf(current).operator;
            if (!std.mem.eql(u8, text, "true") and !std.mem.eql(u8, text, "false")) continue;
            try context.report(module.spanOf(current).line, .resilience, root.boolean_flag_argument, context.rule.?.severity);
        }
    }
}

/// whether the front-end read this call as the operand of a `new`
fn isConstructed(module: *const ir.Module, index: ir.NodeIndex) bool {
    const parent = module.parentOf(index) orelse return false;
    if (module.kindOf(parent) != .unary) return false;
    return std.mem.eql(u8, module.nodeOf(parent).operator, "new");
}

/// a `for..of` whose body builds an array by pushing into it
///
/// a loop that pushes is a map, a filter or a reduce written the long way: the
/// reader has to run the loop in their head to learn what the result holds, and
/// the accumulator is a mutable binding the rest of the rule set forbids. only a
/// `for..of` counts, a property call is what counts as pushing (`push(item)` on a
/// plain function is not this rule's business), and a nested function's `push`
/// belongs to that function
pub fn checkForOfAccumulation(context: *const root.Context) !void {
    const module = context.module orelse return;
    try visitForOf(module, context, module.root);
}

fn visitForOf(module: *const ir.Module, context: *const root.Context, index: ir.NodeIndex) anyerror!void {
    if (isForOf(module, index)) {
        // a for..of appends its body last, after the declaration and the iterable
        if (module.lastChildOf(index)) |body| {
            if (holdsAccumulatorCall(module, body)) {
                try context.report(module.spanOf(index).line, .resilience, root.for_of_accumulation, context.rule.?.severity);
                return;
            }
        }
    }

    var child = module.firstChildOf(index);
    while (child) |current| : (child = module.nextSiblingOf(current)) {
        try visitForOf(module, context, current);
    }
}

fn isForOf(module: *const ir.Module, index: ir.NodeIndex) bool {
    if (module.kindOf(index) != .for_stmt) return false;
    return std.mem.eql(u8, module.nodeOf(index).operator, "of");
}

/// whether a `push` or `unshift` call sits in `index`'s subtree, skipping the
/// subtrees of nested functions
fn holdsAccumulatorCall(module: *const ir.Module, index: ir.NodeIndex) bool {
    if (module.kindOf(index) == .call) {
        const callee = module.firstChildOf(index) orelse return false;
        if (module.kindOf(callee) == .member) {
            const name = module.nodeOf(callee).name;
            if (std.mem.eql(u8, name, "push") or std.mem.eql(u8, name, "unshift")) return true;
        }
    }

    var child = module.firstChildOf(index);
    while (child) |current| : (child = module.nextSiblingOf(current)) {
        if (module.kindOf(current).isCallable()) continue;
        if (holdsAccumulatorCall(module, current)) return true;
    }
    return false;
}

/// a run of three or more branches that all test one subject
///
/// the shipped switch ban says to use a dispatch table, and an if-chain of
/// predicate tests and early returns is the same construct with the same
/// properties: one linear scan, one place to edit to add a case, and no place
/// that lists the cases. it passes the ban, which is why it needs its own rule
///
/// the run is recognisable without types, because every branch tests the same
/// subject and every branch returns. two shapes count: sibling `if` statements
/// that return and carry no `else`, grouped into runs of one subject so a single
/// unrelated guard in front of the run does not hide it, and an `else if` chain,
/// counted once at its head and only when every link of it is an `if`
pub fn checkIfChainDispatch(context: *const root.Context) !void {
    const module = context.module orelse return;
    var dispatch = Dispatch{ .module = module, .context = context };

    for (context.walk) |entry| {
        switch (entry.kind) {
            .block, .case_clause => try dispatch.scanStatements(entry.index),
            .if_stmt => try dispatch.scanChain(entry.index),
            else => {},
        }
    }
}

const Dispatch = struct {
    module: *const ir.Module,
    context: *const root.Context,
    group_subject: []const u8 = "",
    group_line: u32 = 0,
    group_count: usize = 0,

    /// the run in progress, which the detector groups by subject: a dispatch run
    /// is often preceded by one unrelated guard, and requiring the whole
    /// sequence to agree would hide every such run
    fn scanStatements(self: *Dispatch, container: ir.NodeIndex) !void {
        var child = self.module.firstChildOf(container);
        while (child) |statement| : (child = self.module.nextSiblingOf(statement)) {
            // a `case` clause holds its case value first, which is not a statement
            if (!self.module.kindOf(statement).isStatement()) continue;

            const subject = branchSubject(self.module, statement) orelse {
                try self.flushGroup();
                continue;
            };
            if (self.group_count > 0 and !std.mem.eql(u8, self.group_subject, subject)) try self.flushGroup();
            if (self.group_count == 0) {
                self.group_subject = subject;
                self.group_line = self.module.spanOf(statement).line;
            }
            self.group_count += 1;
        }
        try self.flushGroup();
    }

    fn flushGroup(self: *Dispatch) !void {
        const count = self.group_count;
        const line = self.group_line;
        self.group_count = 0;
        if (count < dispatch_branch_minimum) return;
        try report(self.context, line, count);
    }

    /// an `else if` chain, reported at its head only, because a chain of n
    /// branches would otherwise report itself n minus two times. a chain whose
    /// `else` is not another `if` is not a chain at all, which is what the
    /// detector's own early return says
    fn scanChain(self: *Dispatch, head: ir.NodeIndex) !void {
        if (isElseBranch(self.module, head)) return;

        var count: usize = 0;
        var subject: []const u8 = "";
        var same_subject = true;
        var current: ?ir.NodeIndex = head;
        while (current) |branch| {
            const condition = self.module.firstChildOf(branch) orelse break;
            const branch_subject = subjectText(self.module, condition);
            if (count == 0) subject = branch_subject else if (!std.mem.eql(u8, subject, branch_subject)) same_subject = false;
            count += 1;

            const next = elseBranchOf(self.module, branch) orelse break;
            if (self.module.kindOf(next) != .if_stmt) return;
            current = next;
        }

        if (count < dispatch_branch_minimum or !same_subject) return;
        try report(self.context, self.module.spanOf(head).line, count);
    }
};

const dispatch_branch_minimum = 3;

fn report(context: *const root.Context, line: u32, count: usize) !void {
    const message = try std.fmt.allocPrint(context.allocator, root.if_chain_dispatch, .{count});
    defer context.allocator.free(message);
    try context.report(line, .resilience, message, context.rule.?.severity);
}

/// the subject an `if` statement tests, when that statement is one branch of a
/// dispatch: no `else`, and a branch that returns either the value or nothing
fn branchSubject(module: *const ir.Module, statement: ir.NodeIndex) ?[]const u8 {
    if (module.kindOf(statement) != .if_stmt) return null;

    const condition = module.firstChildOf(statement) orelse return null;
    const then_branch = module.nextSiblingOf(condition) orelse return null;
    if (elseBranchOf(module, statement) != null) return null;
    if (!branchReturns(module, then_branch)) return null;
    return subjectText(module, condition);
}

/// the `else` of an `if`, which the front-end appends after the branch it runs
fn elseBranchOf(module: *const ir.Module, statement: ir.NodeIndex) ?ir.NodeIndex {
    const condition = module.firstChildOf(statement) orelse return null;
    const then_branch = module.nextSiblingOf(condition) orelse return null;
    return module.nextSiblingOf(then_branch);
}

/// whether a statement is the `else` half of the `if` that holds it, which is
/// what tells a chain head from a link in it
fn isElseBranch(module: *const ir.Module, statement: ir.NodeIndex) bool {
    const parent = module.parentOf(statement) orelse return false;
    if (module.kindOf(parent) != .if_stmt) return false;
    const else_branch = elseBranchOf(module, parent) orelse return false;
    return else_branch == statement;
}

/// whether a branch hands back a value: a `return`, or a block whose one
/// statement is a `return`
fn branchReturns(module: *const ir.Module, statement: ir.NodeIndex) bool {
    if (module.kindOf(statement) == .return_stmt) return true;
    if (module.kindOf(statement) != .block) return false;
    const only = module.firstChildOf(statement) orelse return false;
    if (module.nextSiblingOf(only) != null) return false;
    return module.kindOf(only) == .return_stmt;
}

/// the subject a condition tests, which is the whole precision of the rule: a
/// comparison is about its left side, a one-argument predicate call is about its
/// argument, and each of those is unwrapped once, in that order, from a unary
/// operand and from a parenthesised expression
fn subjectText(module: *const ir.Module, condition: ir.NodeIndex) []const u8 {
    var current = condition;
    if (module.kindOf(current) == .unary) current = firstChildOr(module, current);
    if (module.kindOf(current) == .paren) current = firstChildOr(module, current);
    if (module.kindOf(current) == .binary) return module.expressionText(firstChildOr(module, current));

    if (module.kindOf(current) == .call) {
        const callee = module.firstChildOf(current) orelse return module.expressionText(current);
        const argument = module.nextSiblingOf(callee) orelse return module.expressionText(current);
        if (module.nextSiblingOf(argument) != null) return module.expressionText(current);
        return module.expressionText(argument);
    }
    return module.expressionText(current);
}

fn firstChildOr(module: *const ir.Module, index: ir.NodeIndex) ir.NodeIndex {
    return module.firstChildOf(index) orelse index;
}

/// a `.all()` read whose `prepare` chain carries no LIMIT
///
/// the chain is walked down from the `.all()` call rather than up from the
/// query, which is what the detector does: `all` is the read, and the statement
/// it runs is the `prepare` call it hangs off through its members, parentheses
/// and `await`. the query text is the literal's own source text, quotes and all,
/// which is then what the two patterns read: any `select`, and a `limit` that is
/// a word of its own
pub fn checkUnboundedCollectionRead(context: *const root.Context) !void {
    const module = context.module orelse return;
    for (context.walk) |entry| {
        if (entry.kind != .call) continue;
        if (!isMemberCall(module, entry.index, "all")) continue;

        const prepare_call = prepareCallOf(module, entry.index) orelse continue;
        const query = queryText(module, prepare_call) orelse continue;
        if (!holds(query, "select", false)) continue;
        if (holds(query, "limit", true)) continue;

        try context.report(module.spanOf(chainStartOf(module, entry.index)).line, .resilience, root.unbounded_collection_read, context.rule.?.severity);
    }
}

/// the node a callee chain begins at. `a.b().c()` is one expression to a reader
/// and the detector reports it where it starts, but a front-end span begins each
/// member and call at the token before it, so the chain is followed down to the
/// value it hangs off
fn chainStartOf(module: *const ir.Module, index: ir.NodeIndex) ir.NodeIndex {
    var current = index;
    while (true) {
        const kind = module.kindOf(current);
        if (kind != .call and kind != .member) return current;
        current = module.firstChildOf(current) orelse return current;
    }
}

/// whether a call invokes the property `name` of something, as `rows.all()` does
fn isMemberCall(module: *const ir.Module, index: ir.NodeIndex, name: []const u8) bool {
    const callee = module.firstChildOf(index) orelse return false;
    if (module.kindOf(callee) != .member) return false;
    return std.mem.eql(u8, module.nodeOf(callee).name, name);
}

/// the `prepare(...)` call a chain hangs off, or null when the chain reaches
/// something else first. each step follows the callee of a call, the object of a
/// member, the operand of an `await` or the inner expression of a parenthesis
fn prepareCallOf(module: *const ir.Module, index: ir.NodeIndex) ?ir.NodeIndex {
    var current = index;
    while (true) {
        switch (module.kindOf(current)) {
            .call => {
                if (isMemberCall(module, current, "prepare")) return current;
                current = module.firstChildOf(current) orelse return null;
            },
            .member, .paren => current = module.firstChildOf(current) orelse return null,
            .unary => {
                if (!std.mem.eql(u8, module.nodeOf(current).operator, "await")) return null;
                current = module.firstChildOf(current) orelse return null;
            },
            else => return null,
        }
    }
}

/// the SQL a `prepare` call was handed. an argument that is not a quoted string
/// or a template is not a query the rule can read, so it is left alone rather
/// than guessed at
fn queryText(module: *const ir.Module, prepare_call: ir.NodeIndex) ?[]const u8 {
    const callee = module.firstChildOf(prepare_call) orelse return null;
    const argument = module.nextSiblingOf(callee) orelse return null;

    return switch (module.kindOf(argument)) {
        .literal => if (isQuoted(module.nodeOf(argument).operator)) module.textOf(argument) else null,
        .template => module.textOf(argument),
        else => null,
    };
}

fn isQuoted(text: []const u8) bool {
    if (text.len < 2) return false;
    return text[0] == '"' or text[0] == '\'';
}

/// whether `text` holds `word`, ignoring case. `whole_word` requires the bytes
/// around it not to continue a word, which is what the `\b` in the pattern
/// means: a column named `delimited` is not a LIMIT
fn holds(text: []const u8, word: []const u8, whole_word: bool) bool {
    var i: usize = 0;
    while (i + word.len <= text.len) : (i += 1) {
        if (!std.ascii.eqlIgnoreCase(text[i .. i + word.len], word)) continue;
        if (!whole_word) return true;
        const before_continues = i > 0 and isWordByte(text[i - 1]);
        const after_continues = i + word.len < text.len and isWordByte(text[i + word.len]);
        if (!before_continues and !after_continues) return true;
    }
    return false;
}

fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// a surface module's stem carries two parts: `<name>.<kind>`, before the
/// extension
const MIN_SURFACE_STEM_PARTS = 2;

/// a union of two or more string literals in a type alias, a property, a
/// parameter or a variable annotation
///
/// the file scope is the suffixed-module convention: a surface module is named
/// `<name>.<kind>.ts`, so an unsuffixed module is the root library or a process
/// entry script, and an entry script cannot use an enum at runtime, which is why
/// the corpus duplicates its string tables there. a `.d.ts` declares a type it
/// does not own, so it is out of scope too
///
/// a return annotation is the one position not read: this detector reports the
/// four above and no function's return, unlike the other three type rules
pub fn checkLiteralUnionEnum(context: *const root.Context) !void {
    if (std.mem.endsWith(u8, context.path, ".d.ts")) return;
    if (naming.stemPartCount(naming.fileNameOf(context.path)) < MIN_SURFACE_STEM_PARTS) return;
    const module = context.module orelse return;

    var table = try typemodel.analyze(context.allocator, context.tokens, module, context.walk);
    defer table.deinit();

    for (table.items) |annotation| {
        if (annotation.position == .return_type) continue;
        const member_count = typemodel.stringLiteralUnionCount(context.tokens, annotation.type_start, annotation.type_end);
        if (member_count == 0) continue;
        const message = try std.fmt.allocPrint(context.allocator, root.literal_union_enum, .{member_count});
        defer context.allocator.free(message);
        // the detector reports the type node's own start, which for each of these
        // positions is the type rather than the declaration that carries it
        try context.report(context.tokens[annotation.type_start].line, .resilience, message, context.rule.?.severity);
    }
}

/// an optional property, in an interface and in a type literal
///
/// the detector has no file scope at all: `detect` does not even receive the
/// path, so a `.d.ts` declares its optionals under the same ban as any other
/// file
///
/// a parameter's `?` is not a property's `?`, and the two rules read the one
/// each bans: this one filters on the member position, so
/// `function send(name?: string)` is silent here and reported by
/// `checkOptionalParameters` instead
pub fn checkOptionalProperties(context: *const root.Context) !void {
    const module = context.module orelse return;

    var table = try typemodel.analyze(context.allocator, context.tokens, module, context.walk);
    defer table.deinit();

    for (table.items) |annotation| {
        if (annotation.position != .property_type) continue;
        if (!annotation.optional) continue;
        // the detector reports the property signature's own start, which is the
        // member rather than its annotation
        // the table declares this rule an error and this site has emitted a warning
        // since the rule landed, so the two disagree: routing this through
        // `context.rule.?` would turn every optional property into a failing check,
        // which is a change no corpus records. the pair waits on a decision
        try context.report(context.tokens[annotation.report_start].line, .resilience, root.optional_property, .warn);
    }
}

/// an optional parameter, on any callable: a function, a method, an arrow, a
/// signature, or a constructor
///
/// a class field's `?` is a third form and is not read here. a field is state the
/// class owns rather than a value it was handed, so the type model never reads a
/// class body, which is the same exclusion `checkReadonlyCollectionSignatures`
/// documents for a mutable field
pub fn checkOptionalParameters(context: *const root.Context) !void {
    const module = context.module orelse return;

    var table = try typemodel.analyze(context.allocator, context.tokens, module, context.walk);
    defer table.deinit();

    for (table.items) |annotation| {
        if (annotation.position != .parameter_type) continue;
        if (!annotation.optional) continue;
        // the detector reports the parameter's own start rather than its
        // annotation's, so a leading `...` or `readonly` is included
        // the table declares this rule an error and this site has emitted a warning
        // since the rule landed, the same disagreement `checkOptionalProperties`
        // carries
        try context.report(context.tokens[annotation.report_start].line, .resilience, root.optional_parameter, .warn);
    }
}

/// an optional method signature in an object type: `m?(): void`
///
/// such a member holds a parameter list and a return rather than one type
/// expression, so the reader records the member's own start instead of an
/// annotation, and this reads that
pub fn checkOptionalMethods(context: *const root.Context) !void {
    const module = context.module orelse return;

    var table = try typemodel.analyze(context.allocator, context.tokens, module, context.walk);
    defer table.deinit();

    for (table.optional_signatures) |report_token| {
        try context.report(context.tokens[report_token].line, .resilience, root.optional_method, context.rule.?.severity);
    }
}

/// an optional member of a class body, a field (`x?: T`) or a method (`m?(): R`)
///
/// the parser records where each one starts, because the tree keeps the `?` as a
/// descendant count beside the class, which is a number rather than a place
///
/// a class body is the one container the type model does not read: a field is
/// state the class owns rather than a value it was handed, so the reader stops at
/// the class, and the recording above is what makes the member reachable
pub fn checkOptionalClassMembers(context: *const root.Context) !void {
    const module = context.module orelse return;

    for (module.optional_class_members.items) |member| {
        try context.report(context.tokens[member.start].line, .resilience, root.optional_class_member, context.rule.?.severity);
    }
}

/// a mutable array in a parameter, a function's return type or an object type's
/// property
///
/// a type alias and a local binding are out of scope on purpose: a separate rule,
/// `require-readonly-type-alias`, covers that form. a class field is out of scope
/// for the opposite reason, because a mutable field is state the class owns
/// rather than a value it was handed, and the reader never reads a field's
/// annotation, so that exclusion comes for free
pub fn checkReadonlyCollectionSignatures(context: *const root.Context) !void {
    const module = context.module orelse return;

    var table = try typemodel.analyze(context.allocator, context.tokens, module, context.walk);
    defer table.deinit();

    for (table.items) |annotation| {
        const report_token = switch (annotation.position) {
            // a return annotation is reported at the type itself, while a
            // parameter and a property are reported at the declaration that
            // carries them
            .return_type => annotation.type_start,
            .parameter_type, .property_type => annotation.report_start,
            .alias_type, .variable_type => continue,
        };
        if (!typemodel.isMutableArrayType(context.tokens, annotation.type_start, annotation.type_end)) continue;
        try context.report(context.tokens[report_token].line, .resilience, root.readonly_collection_signature, context.rule.?.severity);
    }
}

/// a mutable property of a type literal
///
/// the detector walks `TypeLiteral` nodes only, so a property of an interface is
/// never reported. that is its own narrowing rather than an oversight, and the
/// reader keeps it as written: the annotation records which object type the
/// member belongs to, and only a type literal's members are read here
pub fn checkReadonlyTypeMembers(context: *const root.Context) !void {
    const module = context.module orelse return;

    var table = try typemodel.analyze(context.allocator, context.tokens, module, context.walk);
    defer table.deinit();

    for (table.items) |annotation| {
        // only a property of a type literal carries the object kind, so the test
        // on it also decides the position
        if (annotation.object != .type_literal) continue;
        if (annotation.readonly) continue;
        try context.report(context.tokens[annotation.report_start].line, .resilience, root.readonly_type_member, context.rule.?.severity);
    }
}

/// an exported async operation whose declared result is a bare boolean or number
///
/// a scalar result carries no failure channel, so a caller cannot tell the
/// operation's real answer from its error case and the reason the operation
/// already holds is dropped at the boundary that had it. an operation the file
/// does not export is out of scope: the detector requires the `export` modifier,
/// so a module-private helper's failure is read by the file that declares it
///
/// the detector walks function declarations and variable statements, which is
/// three shapes here: an exported `async function`, an exported declarator whose
/// initializer is an async arrow, and the same with a function expression
pub fn checkScalarFailureReturn(context: *const root.Context) !void {
    const module = context.module orelse return;

    for (context.walk) |entry| {
        switch (entry.kind) {
            .function_decl => try checkScalarDeclaration(context, module, entry.index),
            .variable_decl => try checkScalarDeclarator(context, module, entry.index),
            else => {},
        }
    }
}

/// `export async function f(): Promise<boolean>`
///
/// the reported line is the declaration's own `getStart()` in the detector, and
/// its modifiers are part of that node, so an `export` on a line of its own is
/// where the finding lands
fn checkScalarDeclaration(context: *const root.Context, module: *const ir.Module, index: ir.NodeIndex) !void {
    // an anonymous `export default async function (): Promise<boolean>` declares
    // no name, and the detector requires one
    if (module.nodeOf(index).name.len == 0) return;

    // the detector's export test is the modifier on the declaration itself. a
    // class method and an object literal's method reach this tree as callables
    // too, and neither is exported, so this keeps them out as well
    const wrapper = module.parentOf(index) orelse return;
    if (module.kindOf(wrapper) != .export_decl) return;
    if (!declaresScalarPromise(context, module, index)) return;

    try context.report(module.spanOf(wrapper).line, .resilience, root.scalar_failure_return, context.rule.?.severity);
}

/// `export const f = async (): Promise<boolean> => ...`
///
/// the reported node is the declarator, which the detector reads as a
/// `VariableDeclaration`: the modifiers belong to the statement around it, so the
/// finding lands on the name rather than on the `const`. a destructured
/// declarator names no identifier and is skipped, the same way the detector's own
/// `isIdentifier` test skips it
fn checkScalarDeclarator(context: *const root.Context, module: *const ir.Module, index: ir.NodeIndex) !void {
    const wrapper = module.parentOf(index) orelse return;
    if (module.kindOf(wrapper) != .export_decl) return;

    // the parser appends a declarator's initializer as the child straight after
    // that declarator's name, so the name's next sibling is its own value
    var child = module.firstChildOf(index);
    while (child) |current| : (child = module.nextSiblingOf(current)) {
        if (module.kindOf(current) != .identifier) continue;
        if (module.nodeOf(current).binding != .variable) continue;

        const initializer = module.nextSiblingOf(current) orelse continue;
        if (!module.kindOf(initializer).isCallable()) continue;
        if (!declaresScalarPromise(context, module, initializer)) continue;

        try context.report(module.spanOf(current).line, .resilience, root.scalar_failure_return, context.rule.?.severity);
    }
}

/// whether a callable is async and declares a `Promise<boolean>` or
/// `Promise<number>`, which is the pair the detector reports on
fn declaresScalarPromise(context: *const root.Context, module: *const ir.Module, index: ir.NodeIndex) bool {
    const span = module.spanOf(index);
    const callable_start = typemodel.tokenAtOrAfter(context.tokens, span.start);
    if (!isAsyncCallable(context.tokens, callable_start)) return false;

    const declared = typemodel.returnTypeOfNode(module, context.tokens, index) orelse return false;
    return isScalarPromise(context.tokens, declared);
}

/// whether a callable carries the `async` modifier
///
/// the statement parser consumes `async` before it hands an `async function`
/// declaration to the function parser, so a declaration's span begins at its own
/// keyword while an arrow or a function expression begins at `async` itself. the
/// scan covers the token before the span as well as the span's first token, which
/// answers both shapes without asking which one it is, and the two are the whole
/// window: only `abstract` can stand between an `async` modifier and the keyword
/// in a statement position
fn isAsyncCallable(tokens: []const Token, callable_start: usize) bool {
    const from = if (callable_start == 0) 0 else callable_start - 1;
    for (tokens[from..@min(callable_start + 1, tokens.len)]) |token| {
        if (token.isWord("async")) return true;
    }
    return false;
}

/// `Promise`, `<`, the settled type, `>`: four tokens and no more, so
/// `Promise<boolean[]>` and `Promise<boolean | undefined>` are other results
const PROMISE_SCALAR_TOKENS = 4;

/// whether a return type is a reference named `Promise` over a bare `boolean` or
/// `number`
///
/// the detector reads the settled type as its own source text and compares that
/// with the two scalars, so the scalar has to be the whole of it and the
/// reference has to be named `Promise` exactly: `globalThis.Promise<boolean>` is
/// a different name, and `Promise<Array<boolean>>` a different result
fn isScalarPromise(tokens: []const Token, declared: typemodel.Extent) bool {
    if (declared.end - declared.start != PROMISE_SCALAR_TOKENS) return false;

    const name = tokens[declared.start];
    const settled = tokens[declared.start + 2];
    if (!name.isWord("Promise")) return false;
    if (!tokens[declared.start + 1].isPunct("<")) return false;
    if (!settled.isWord("boolean") and !settled.isWord("number")) return false;
    return tokens[declared.start + 3].isPunct(">");
}

/// the number of distinct files that must declare one body for the copy to be a defect
/// one other file is enough: the same implementation written twice is one decision written
/// twice, which is the whole rule
const DUPLICATE_BODY_FILE_THRESHOLD = 2;

/// the number of distinct files that must write one computation for the copies to be a
/// defect
/// one other file is enough: the same expression in two modules is one decision
/// written twice, which is the whole rule
const DUPLICATE_COMPUTATION_FILE_THRESHOLD = 2;

/// how many times one statement must be written before the copies are a defect
/// the detector counts OCCURRENCES rather than distinct files, so one file that writes the
/// same statement twice holds the whole defect
const DUPLICATE_STATEMENT_THRESHOLD = 2;

/// a function body written byte for byte into another file under the same name
/// the run's index holds one count per `name|body` fingerprint, so the verdict is one
/// lookup per declaration rather than a walk of the run
/// the count is of distinct files and
/// the declaring file always counts itself, so a count under the threshold is a body
/// nothing outside this file writes
/// the reported line is the body's own start, which is where the detector's
/// `body.getStart()` lands: the `{` of a block, or the first token of an arrow's expression
/// body
pub fn checkDuplicatedFunctionBody(
    allocator: std.mem.Allocator,
    index: *const root.FingerprintIndex,
    project: *const root.Project,
    path: []const u8,
    rule: *const root.Rule,
    findings: *std.ArrayList(root.Finding),
) std.mem.Allocator.Error!void {
    for (project.body_fingerprints.items) |fingerprint| {
        const owners = index.body_files.get(fingerprint.key) orelse continue;
        if (owners.files < DUPLICATE_BODY_FILE_THRESHOLD) continue;

        // the message names the function, so it is formatted rather than taken from the
        // table as a finished string
        // the format is the same constant the table names, so
        // the wording still has one source
        const message = try std.fmt.allocPrint(allocator, root.duplicated_function_body, .{fingerprint.name});
        defer allocator.free(message);
        try findings.append(allocator, .{
            .path = try allocator.dupe(u8, path),
            .line = fingerprint.line,
            .message = try allocator.dupe(u8, message),
            .layer = rule.layer.name(),
            .severity = rule.severity,
        });
    }
}

/// every copy of a statement the run writes more than once
///
/// the run's index holds one count per collapsed statement text, and the verdict reads the
/// count of the file's own sites: every occurrence of a repeated statement is reported, at
/// the literal's own line rather than at the call that prepares it
/// the message is the table's
/// own, so it names nothing and needs no format
pub fn checkDuplicatedStatementText(
    allocator: std.mem.Allocator,
    index: *const root.FingerprintIndex,
    project: *const root.Project,
    path: []const u8,
    rule: *const root.Rule,
    findings: *std.ArrayList(root.Finding),
) std.mem.Allocator.Error!void {
    for (project.statement_sites.items) |site| {
        const occurrences = index.statement_occurrences.get(site.key) orelse continue;
        if (occurrences < DUPLICATE_STATEMENT_THRESHOLD) continue;

        try findings.append(allocator, .{
            .path = try allocator.dupe(u8, path),
            .line = site.line,
            .message = try allocator.dupe(u8, rule.message),
            .layer = rule.layer.name(),
            .severity = rule.severity,
        });
    }
}

/// a computation written into another file
/// the run's index holds one count per collapsed expression text, so the verdict is one
/// lookup per site rather than a walk of the run. the count is of distinct files and the
/// writing file always counts itself, so a count under the threshold is an expression
/// nothing outside this file writes
/// the reported line is the expression's own start, which is where the detector's
/// `node.getStart()` lands rather than where the outermost node's span begins
///
/// the site stays quiet where the sibling duplicate-body rule already reports the same line:
/// that rule names the body, and a reader who fixes the body has fixed this computation too
pub fn checkDuplicatedComputation(
    allocator: std.mem.Allocator,
    index: *const root.FingerprintIndex,
    project: *const root.Project,
    path: []const u8,
    rule: *const root.Rule,
    findings: *std.ArrayList(root.Finding),
) std.mem.Allocator.Error!void {
    for (project.computation_sites.items) |site| {
        const owners = index.computation_files.get(site.key) orelse continue;
        if (owners.files < DUPLICATE_COMPUTATION_FILE_THRESHOLD) continue;

        // a body the run writes in two files is the body rule's finding, and this site is the
        // same line of the same code. a body the run collects in this file alone is not, and
        // the site is reported
        if (site.enclosing_body) |body_key| {
            if (index.body_files.get(body_key)) |body_owners| {
                if (body_owners.files >= DUPLICATE_BODY_FILE_THRESHOLD) continue;
            }
        }

        // the message names the expression and how many OTHER files write it, so it is
        // formatted rather than taken from the table as a finished string
        const others = owners.files - 1;
        const message = try duplicatedComputationMessage(allocator, site.key, others);
        defer allocator.free(message);
        try findings.append(allocator, .{
            .path = try allocator.dupe(u8, path),
            .line = site.line,
            .message = try allocator.dupe(u8, message),
            .layer = rule.layer.name(),
            .severity = rule.severity,
        });
    }
}

/// the row's message: the expression's text and how many other files write it
/// the table's format takes the plural as its third argument, because one other file and
/// several are both ordinary cases for this rule
fn duplicatedComputationMessage(allocator: std.mem.Allocator, expression: []const u8, others: u32) ![]u8 {
    const plural = if (others == 1) "" else "s";
    return std.fmt.allocPrint(allocator, root.duplicated_computation, .{ expression, others, plural });
}

/// a body the run declares under more than one name, which is the blind spot of the accepted
/// body rule: that rule keys a declaration on its name beside its body, so a copy whose author
/// renamed the declaration is a different key and nothing reports it there
///
/// the run's index holds one group per collapsed body text, with the distinct files and the
/// distinct names that declare it, and a group whose declarations all keep one name belongs to
/// the sibling rule rather than to this one
///
/// a body whose defect the sibling computation rule already names stays quiet, because the two
/// rules would otherwise report one body at one line twice, and the computation's row is the
/// one that names what actually has to move
/// that coverage comes from the collection the computation rule drives, so a project that turns
/// that rule off runs this one without it, exactly as the computation rule runs without the body
/// rule's own suppression when the body family is not collected
pub fn checkRenamedDuplicateBody(
    allocator: std.mem.Allocator,
    index: *const root.FingerprintIndex,
    project: *const root.Project,
    path: []const u8,
    rule: *const root.Rule,
    findings: *std.ArrayList(root.Finding),
) std.mem.Allocator.Error!void {
    // a smoke module contributes no body to the run's grouping and reports no row of its own,
    // while the collection the two body rules share reads one like any other file
    if (std.mem.endsWith(u8, path, root.smoke_module_suffix)) return;

    for (project.body_fingerprints.items) |fingerprint| {
        const group = index.renamed_bodies.get(fingerprint.bodyText()) orelse continue;
        if (group.files.files < root.minimum_duplicate_files) continue;
        if (group.names.items.len < root.minimum_renamed_body_names) continue;
        if (group.covered) continue;

        const message = try renamedDuplicateBodyMessage(allocator, fingerprint.name, group, path);
        defer allocator.free(message);
        try findings.append(allocator, .{
            .path = try allocator.dupe(u8, path),
            .line = fingerprint.line,
            .message = try allocator.dupe(u8, message),
            .layer = rule.layer.name(),
            .severity = rule.severity,
        });
    }
}

/// the row's message: the declaration's name, how many declarations the run writes under this
/// body, how many files it spans, the other names it is declared under and one of those files
fn renamedDuplicateBodyMessage(
    allocator: std.mem.Allocator,
    name: []const u8,
    group: root.RenamedBody,
    path: []const u8,
) ![]u8 {
    const other_names = try commaListedNames(allocator, group.names.items, name);
    defer allocator.free(other_names);
    return std.fmt.allocPrint(allocator, root.renamed_duplicate_body, .{
        name,
        group.sites,
        group.files.files,
        other_names,
        exampleFileOf(group, path),
    });
}

/// the names a row lists, apart from the one it reports, joined with a comma
fn commaListedNames(allocator: std.mem.Allocator, names: []const []const u8, name: []const u8) ![]u8 {
    var listed: std.ArrayList(u8) = .empty;
    errdefer listed.deinit(allocator);
    for (names) |candidate| {
        if (std.mem.eql(u8, candidate, name)) continue;
        if (listed.items.len > 0) try listed.appendSlice(allocator, ", ");
        try listed.appendSlice(allocator, candidate);
    }
    return listed.toOwnedSlice(allocator);
}

/// the file a row names as its example: the first file of the group other than the one the row
/// reports in
/// the group keeps its first two files rather than a count of them, because a report inside the
/// first file has to name the second
/// both fallbacks are unreachable for a group a verdict can find, which is one a fingerprint put
/// there and so one with a file: they are a safety net rather than a guard, because naming the
/// reporting file itself is a stranger row than no example, and neither is worth a panic
fn exampleFileOf(group: root.RenamedBody, path: []const u8) []const u8 {
    const first = group.first_file orelse return path;
    if (!std.mem.eql(u8, first, path)) return first;
    return group.second_file orelse first;
}

const config = @import("../config.zig");
const probe = @import("probe.zig");

test "a mutable property of a type literal is reported, and an interface's is not" {
    const message = "This property is mutable. Add `readonly`, and build a new object when a layer needs a changed copy.";
    const source =
        \\export type Options = {
        \\  readonly kept: string;
        \\  changed: number;
        \\  spread:
        \\    boolean;
        \\};
        \\
        \\export interface Draft {
        \\  changed: string;
        \\}
        \\
    ;
    try probe.expect(.resilience, "probe.ts", source, &.{
        "3: " ++ message,
        // a property is reported where it starts, not where its type starts
        "4: " ++ message,
    });
}

test "a nested type literal is read and a method or index signature is not a property" {
    const message = "This property is mutable. Add `readonly`, and build a new object when a layer needs a changed copy.";
    const source =
        \\export type Nested = {
        \\  readonly inner: {
        \\    changed: string;
        \\  };
        \\  read(key: string): string;
        \\  [key: string]: string;
        \\};
        \\
        \\export class Holder {
        \\  changed = "x";
        \\}
        \\
    ;
    try probe.expect(.resilience, "probe.ts", source, &.{
        "3: " ++ message,
    });
}

test "a readonly member, a signature and a declared class field are out of scope" {
    const source =
        \\export type Guarded = {
        \\  readonly first: string;
        \\  readonly second: number;
        \\  readonly third: readonly string[];
        \\};
        \\
        \\export class Holder {
        \\  private changed: string = "x";
        \\}
        \\
    ;
    try probe.expect(.resilience, "probe.ts", source, &.{});
}

test "a mutable array in a parameter, a return and a property is reported" {
    const message = "This signature hands over a mutable array. Declare it as `readonly T[]` or `ReadonlyArray<T>`.";
    const source =
        \\export type Tracks = {
        \\  readonly queue: Track[];
        \\  readonly done: Array<Track>;
        \\};
        \\
        \\export interface Player {
        \\  readonly history: Track[];
        \\}
        \\
        \\export type Handoff = (rows: Track[]) => Track[];
        \\
        \\export function order(queue: Track[]): Track[] {
        \\  return queue;
        \\}
        \\
        \\export function gather(entries: Array<Track>): Array<Track> {
        \\  return entries;
        \\}
        \\
    ;
    try probe.expect(.resilience, "probe.ts", source, &.{
        "2: " ++ message,
        "3: " ++ message,
        "7: " ++ message,
        "10: " ++ message,
        "10: " ++ message,
        "12: " ++ message,
        "12: " ++ message,
        "16: " ++ message,
        "16: " ++ message,
    });
}

test "a readonly array, a readonly reference, a union and a qualified name are not reported" {
    const message = "This signature hands over a mutable array. Declare it as `readonly T[]` or `ReadonlyArray<T>`.";
    const source =
        \\export type Held = {
        \\  readonly frozen: readonly Track[];
        \\  readonly ref: ReadonlyArray<Track>;
        \\  readonly either: Track[] | Set<Track>;
        \\  readonly qualified: globalThis.Array<Track>;
        \\  readonly element: Track[][];
        \\};
        \\
        \\export function keep(queue: readonly Track[], done: ReadonlyArray<Track>): readonly Track[] {
        \\  return queue;
        \\}
        \\
        \\export type Predicate = {
        \\  readonly maybe: Track extends string ? string : Track[];
        \\  readonly spread:
        \\    Track[];
        \\  readonly guarded: string & {}[];
        \\  readonly make: () => Track[];
        \\};
        \\
    ;
    try probe.expect(.resilience, "probe.ts", source, &.{
        // an array of arrays is still an array, so that one member reports
        "6: " ++ message,
        // a property is reported where it starts, not where its type starts
        "15: " ++ message,
        // the property's own type is a function, so the one report here is the
        // function's return type, and the guard keeps it from being counted twice
        "18: " ++ message,
    });
}

test "a class field, a type alias and a local binding are out of scope" {
    const source =
        \\export type Buffer = Track[];
        \\export const shared: Track[] = [];
        \\
        \\export class Holder {
        \\  private readonly queue: Track[] = [];
        \\}
        \\
    ;
    try probe.expect(.resilience, "probe.ts", source, &.{});
}

test "an optional property is reported in an interface and a type literal, and a class field by the sibling rule" {
    const source =
        \\export interface Draft {
        \\  readonly channel?: string;
        \\}
        \\
        \\export type Options = { readonly retries?: number };
        \\
        \\export function fill(suffix?: string): string {
        \\  return suffix ?? "";
        \\}
        \\
        \\export class Holder {
        \\  readonly channel?: string;
        \\}
        \\
    ;
    const rows = &.{
        "2: This property is optional. Make it required and default it at the boundary, or model the states as a discriminated union.",
        "5: This property is optional. Make it required and default it at the boundary, or model the states as a discriminated union.",
        // the parameter rule reports the same run's `suffix?: string`
        "7: This parameter is optional. Give it a default value, or model the absence as an `Outcome` from lib/outcome.ts.",
        // and the class member rule reports the class field, which the type model
        // never reads and the property rule therefore never saw
        "12: This class member is optional. Initialise or implement it where the class is constructed, or model the states as a discriminated union.",
    };
    try probe.expect(.resilience, "probe.ts", source, rows);
    // a declaration file is in scope, unlike the literal-union rule's
    try probe.expect(.resilience, "probe.d.ts", source, rows);
}

test "an optional parameter is reported on a function, a constructor and a method, and the forms around it are not" {
    const source =
        \\export function send(topic: string, retries?: number): void {}
        \\export class Client {
        \\  constructor(readonly url?: string) {}
        \\  fetch(path?: string): void {}
        \\}
        \\export const log = (level: string): void => {};
        \\export type Handler = { onEvent?(event: string): void };
        \\
    ;
    const parameter_message = "This parameter is optional. Give it a default value, or model the absence as an `Outcome` from lib/outcome.ts.";
    try probe.expect(.resilience, "probe.ts", source, &.{
        "1: " ++ parameter_message,
        // the modifier comes first on the parameter, so that is where it reports
        "3: " ++ parameter_message,
        "4: " ++ parameter_message,
        // an arrow's parameter is read like any other, and here none is optional:
        // what the run does report at 7 is the object type's optional method, which
        // is a member rather than a parameter and belongs to the sibling rule
        "7: This method is optional. Make it required and implemented on every path, or model the states as a discriminated union.",
    });
}

test "a nested type literal is read and an optional method is not a property" {
    const source =
        \\export type Outer = {
        \\  readonly inner: { readonly deep?: string };
        \\  run?(): void;
        \\};
        \\
    ;
    try probe.expect(.resilience, "probe.ts", source, &.{
        "2: This property is optional. Make it required and default it at the boundary, or model the states as a discriminated union.",
        // the optional method is still not a property: it is a member whose `?`
        // decorates a call signature, so `optional-method` reports it instead
        "3: This method is optional. Make it required and implemented on every path, or model the states as a discriminated union.",
    });
}

test "a readonly modifier does not hide an optional property" {
    const source =
        \\export type Options = {
        \\  readonly first?: string;
        \\  second?: number;
        \\  third: boolean;
        \\};
        \\
    ;
    try probe.expect(.resilience, "probe.ts", source, &.{
        "2: This property is optional. Make it required and default it at the boundary, or model the states as a discriminated union.",
        "3: This property is optional. Make it required and default it at the boundary, or model the states as a discriminated union.",
        // the two members without `readonly` are the readonly rule's business
        "3: This property is mutable. Add `readonly`, and build a new object when a layer needs a changed copy.",
        "4: This property is mutable. Add `readonly`, and build a new object when a layer needs a changed copy.",
    });
}

test "a literal union is reported in the four positions, and a return annotation is not" {
    const source =
        \\export type Wave = "left" | "right";
        \\
        \\export interface Bearing {
        \\  readonly side: "port" | "starboard";
        \\}
        \\
        \\export const limit: "low" | "high" = "low";
        \\
        \\export function steer(direction: "up" | "down"): "forward" | "back" {
        \\  return "forward";
        \\}
        \\
    ;
    try probe.expect(.resilience, "probe.service.ts", source, &.{
        "1: This union of 2 string literals carries no runtime value. Declare a string enum and use its members as the discriminant.",
        "4: This union of 2 string literals carries no runtime value. Declare a string enum and use its members as the discriminant.",
        "7: This union of 2 string literals carries no runtime value. Declare a string enum and use its members as the discriminant.",
        "9: This union of 2 string literals carries no runtime value. Declare a string enum and use its members as the discriminant.",
    });
}

test "a union written across lines with a leading bar is reported at the bar" {
    const source =
        \\export type Wave =
        \\  | "left"
        \\  | "right";
        \\
    ;
    try probe.expect(.resilience, "probe.service.ts", source, &.{
        "2: This union of 2 string literals carries no runtime value. Declare a string enum and use its members as the discriminant.",
    });
}

test "a union inside a type literal is reported and the alias that holds it is not" {
    const source =
        \\export type Heading = { readonly turn: "near" | "far" };
        \\
    ;
    try probe.expect(.resilience, "probe.service.ts", source, &.{
        "1: This union of 2 string literals carries no runtime value. Declare a string enum and use its members as the discriminant.",
    });
}

test "an unsuffixed module and a declaration file are out of scope" {
    const source =
        \\export type Wave = "left" | "right";
        \\
        \\export const limit: "low" | "high" = "low";
        \\
    ;
    try probe.expect(.resilience, "probe.ts", source, &.{});
    try probe.expect(.resilience, "probe.d.ts", source, &.{});
    try probe.expect(.resilience, "probe/service.ts", source, &.{});
}

test "one literal, a mixed union and a parenthesised literal are not reported" {
    const source =
        \\export type Single = "left";
        \\export type Mixed = "left" | "right" | number;
        \\export type Wrapped = ("left") | "right";
        \\export type Named = Left | Right;
        \\
    ;
    try probe.expect(.resilience, "probe.service.ts", source, &.{});
}

test "a for..of that pushes into an array is reported, and the neighbouring shapes are not" {
    const source =
        \\export function collect(records: readonly string[]): readonly string[] {
        \\  const names: string[] = [];
        \\  for (const record of records) {
        \\    names.push(record);
        \\  }
        \\  while (names.length < 3) {
        \\    names.push(records[names.length]);
        \\  }
        \\  for (const record of records) {
        \\    const take = (): void => {
        \\      names.push(record);
        \\    };
        \\    handTo(take);
        \\  }
        \\  for (const record of records) {
        \\    push(record);
        \\  }
        \\  names.unshift("");
        \\  return names;
        \\}
        \\
    ;
    try probe.expect(.resilience, "probe.ts", source, &.{
        "3: This for..of loop builds an array by pushing into it. Use map, filter, flatMap or reduce instead.",
    });
}

test "a collection read with no LIMIT is reported, and the exclusions hold" {
    const source =
        \\export const each = database.prepare("SELECT fish_id FROM catches").all();
        \\export const bounded = database.prepare("SELECT fish_id FROM catches LIMIT 1").all();
        \\export const delimited = database.prepare("SELECT fish_id FROM delimited").all();
        \\export const wrapped = withRetry(database.prepare("SELECT x FROM y")).all();
        \\export const named = database.prepare(query).all();
        \\export const first = database.prepare("SELECT z FROM w").first();
        \\
    ;
    try probe.expect(.resilience, "probe.ts", source, &.{
        "1: This query reads a collection with no LIMIT, so it returns every matching row. Add an explicit LIMIT and paginate when the caller needs everything.",
        "3: This query reads a collection with no LIMIT, so it returns every matching row. Add an explicit LIMIT and paginate when the caller needs everything.",
    });
}

test "a bare boolean argument is reported once per argument" {
    const source =
        \\export const first = callWith(true, value, false);
        \\export const constructed = new Panel(true);
        \\export const named = callWith(flag);
        \\export const nested = callWith({ flag: true });
        \\export const chosen = callWith(flag ? true : false);
        \\
    ;
    try probe.expect(.resilience, "probe.ts", source, &.{
        "1: This call passes a bare boolean literal. Name the behaviour instead, or pass a named enum value.",
        "1: This call passes a bare boolean literal. Name the behaviour instead, or pass a named enum value.",
    });
}

test "a run of three branches over one subject is reported, and shorter or mixed runs are not" {
    const source =
        \\export function labelFor(kind: string): string {
        \\  if (kind === "slam") {
        \\    return "Slam";
        \\  }
        \\  if (kind === "sweep") {
        \\    return "Sweep";
        \\  }
        \\  if (kind === "swipe") {
        \\    return "Swipe";
        \\  }
        \\  return "Unknown";
        \\}
        \\
        \\export function pairFor(kind: string): string {
        \\  if (kind === "a") {
        \\    return "A";
        \\  }
        \\  if (kind === "b") {
        \\    return "B";
        \\  }
        \\  return "Unknown";
        \\}
        \\
        \\export function mixedFor(kind: string, other: string): string {
        \\  if (kind === "a") {
        \\    return "A";
        \\  }
        \\  if (other === "b") {
        \\    return "B";
        \\  }
        \\  if (kind === "c") {
        \\    return "C";
        \\  }
        \\  return "Unknown";
        \\}
        \\
        \\export function chainFor(kind: string): string {
        \\  if (kind === "a") {
        \\    return "A";
        \\  } else if (kind === "b") {
        \\    return "B";
        \\  } else if (kind === "c") {
        \\    return "C";
        \\  }
        \\  return "Unknown";
        \\}
        \\
        \\export function handledFor(kind: string): string {
        \\  if (kind === "a") {
        \\    return "A";
        \\  } else if (kind === "b") {
        \\    return "B";
        \\  } else {
        \\    return "C";
        \\  }
        \\}
        \\
        \\export function assignedFor(kind: string): string {
        \\  var label = "Unknown";
        \\  if (kind === "a") {
        \\    label = "A";
        \\  }
        \\  if (kind === "b") {
        \\    label = "B";
        \\  }
        \\  if (kind === "c") {
        \\    label = "C";
        \\  }
        \\  return label;
        \\}
        \\
        \\export function guardedFor(kind: string, blocked: boolean): string {
        \\  if (blocked) {
        \\    return "blocked";
        \\  }
        \\  if (kind === "a") {
        \\    return "A";
        \\  }
        \\  if (kind === "b") {
        \\    return "B";
        \\  }
        \\  if (kind === "c") {
        \\    return "C";
        \\  }
        \\  return "Unknown";
        \\}
        \\
    ;
    try probe.expect(.resilience, "probe.ts", source, &.{
        "2: These 3 branches dispatch on one subject. Declare a Record or Map from the subject's value to the handler.",
        "38: These 3 branches dispatch on one subject. Declare a Record or Map from the subject's value to the handler.",
        "76: These 3 branches dispatch on one subject. Declare a Record or Map from the subject's value to the handler.",
    });
}

test "any in type position is reported, and a name spelled any is not" {
    const source =
        \\export function widen(values: any[]): Array<any> {
        \\  return values;
        \\}
        \\
        \\export const narrow = (value: unknown): any => value;
        \\
        \\export type Loose = { field: any };
        \\
        \\export const named = { any: "any" };
        \\
        \\export const read = named.any;
        \\
        \\export function keyed(): { any: string } {
        \\  return { any: "value" };
        \\}
        \\
    ;
    try probe.expect(.resilience, "probe.ts", source, &.{
        "1: This `any` type bypasses type safety. Write the type you mean instead.",
        "1: This `any` type bypasses type safety. Write the type you mean instead.",
        "5: This `any` type bypasses type safety. Write the type you mean instead.",
        "7: This `any` type bypasses type safety. Write the type you mean instead.",
        // the two `any` types above are also arrays, so the collection rule
        // reports the parameter and the return separately
        "1: This signature hands over a mutable array. Declare it as `readonly T[]` or `ReadonlyArray<T>`.",
        "1: This signature hands over a mutable array. Declare it as `readonly T[]` or `ReadonlyArray<T>`.",
        // `Loose` is a type literal, so its member belongs to the readonly rule
        "7: This property is mutable. Add `readonly`, and build a new object when a layer needs a changed copy.",
        // and so is the object literal this function returns
        "13: This property is mutable. Add `readonly`, and build a new object when a layer needs a changed copy.",
    });
}

test "an exported async scalar result is reported, and the shapes around it are not" {
    const source =
        \\export
        \\async function load(): Promise<boolean> {
        \\  return true;
        \\}
        \\
        \\export const retry =
        \\  async (attempts: number): Promise<number> => attempts;
        \\
        \\export const shifted: () => Promise<boolean> = async () => true;
        \\
        \\async function hidden(): Promise<boolean> {
        \\  return false;
        \\}
        \\
        \\export function plain(): Promise<boolean> {
        \\  return true;
        \\}
        \\
        \\export async function quiet(): Promise<void> {}
        \\
        \\export async function nested(): Promise<Array<boolean>> {
        \\  return [];
        \\}
        \\
        \\export async function unioned(): Promise<boolean | string> {
        \\  return "unknown";
        \\}
        \\
        \\export default async function (): Promise<boolean> {
        \\  return true;
        \\}
        \\
        \\export class Worker {
        \\  async run(): Promise<boolean> {
        \\    return true;
        \\  }
        \\}
        \\
        \\export const named = async function (attempts: number): Promise<number> {
        \\  return attempts;
        \\};
        \\
        \\export async function aliased(): Settled<boolean> {
        \\  return true;
        \\}
        \\
    ;
    try probe.expect(.resilience, "probe.ts", source, &.{
        // the declaration's modifiers are its own node's start, so the `export`
        // on a line of its own is where the finding lands
        "1: This async operation reports its failure as a bare boolean or number, so a caller cannot tell the answer from the error. Return an outcome value that names the failure reason.",
        // a declarator is reported at its name, not at the `const`, and its
        // arrow sits on the next line
        "6: This async operation reports its failure as a bare boolean or number, so a caller cannot tell the answer from the error. Return an outcome value that names the failure reason.",
        "39: This async operation reports its failure as a bare boolean or number, so a caller cannot tell the answer from the error. Return an outcome value that names the failure reason.",
    });
}

/// the row a duplicate-body finding produces, built from the table's message so a wording
/// change is one edit
fn duplicateBodyRow(allocator: std.mem.Allocator, path: []const u8, line: u32, name: []const u8) ![]const u8 {
    const message = try std.fmt.allocPrint(allocator, root.duplicated_function_body, .{name});
    defer allocator.free(message);
    return std.fmt.allocPrint(allocator, "{s}:{d}: {s}", .{ path, line, message });
}

test "a body written into another file under the same name is reported, and the shapes the detector does not collect are not" {
    const allocator = std.testing.allocator;

    // the four names that pair up
    // `charge` and `settle` put the body's `{` on a line of its
    // own in the second file, `makeCharge` is a function expression in one and an arrow in
    // the other, and the two are keyed on the variable's name whichever shape the
    // initializer has
    const charge = try duplicateBodyRow(allocator, "src/a.service.ts", 1, "charge");
    defer allocator.free(charge);
    const split_charge = try duplicateBodyRow(allocator, "src/b.service.ts", 2, "charge");
    defer allocator.free(split_charge);
    const settle = try duplicateBodyRow(allocator, "src/a.service.ts", 5, "settle");
    defer allocator.free(settle);
    const split_settle = try duplicateBodyRow(allocator, "src/b.service.ts", 8, "settle");
    defer allocator.free(split_settle);
    const make_charge = try duplicateBodyRow(allocator, "src/a.service.ts", 9, "makeCharge");
    defer allocator.free(make_charge);
    const arrow_charge = try duplicateBodyRow(allocator, "src/b.service.ts", 13, "makeCharge");
    defer allocator.free(arrow_charge);

    // the computations those two files hold. `alpha` and `beta` are the renamed pair and
    // `Ledger.charge` is a method, and the body family collects neither, so those sites are
    // reported: the body family's own rows do not cover them
    // the sites inside `charge`, `settle` and `makeCharge` are silent, because those bodies ARE
    // written in two files and the body rule reports them
    const alpha_round_here = try duplicatedComputationRow(allocator, "src/a.service.ts", 25, "Math.round(amount / rate)", 1);
    defer allocator.free(alpha_round_here);
    const alpha_floor_here = try duplicatedComputationRow(allocator, "src/a.service.ts", 25, "Math.floor(amount * rate)", 1);
    defer allocator.free(alpha_floor_here);
    const ledger_round_here = try duplicatedComputationRow(allocator, "src/a.service.ts", 32, "Math.round(amount * rate)", 1);
    defer allocator.free(ledger_round_here);
    const ledger_floor_here = try duplicatedComputationRow(allocator, "src/a.service.ts", 32, "Math.floor(amount / rate)", 1);
    defer allocator.free(ledger_floor_here);
    const alpha_round_there = try duplicatedComputationRow(allocator, "src/b.service.ts", 18, "Math.round(amount / rate)", 1);
    defer allocator.free(alpha_round_there);
    const alpha_floor_there = try duplicatedComputationRow(allocator, "src/b.service.ts", 18, "Math.floor(amount * rate)", 1);
    defer allocator.free(alpha_floor_there);
    const ledger_round_there = try duplicatedComputationRow(allocator, "src/b.service.ts", 25, "Math.round(amount * rate)", 1);
    defer allocator.free(ledger_round_there);
    const ledger_floor_there = try duplicatedComputationRow(allocator, "src/b.service.ts", 25, "Math.floor(amount / rate)", 1);
    defer allocator.free(ledger_floor_there);

    try probe.expectProject(.resilience, &.{
        // `shadow` is declared twice in this file under one name and one body, so the count
        // of FILES is one and neither declaration is a site
        // `alpha` and `beta` share a body under two names in the two files, which is the
        // renamed rule's case and not this one
        // `tiny` is under the minimum
        // the class method's body is a byte-identical copy of `charge`'s, and the detector
        // collects no method
        // the second file writes its bodies across more lines than the first, which the
        // collapse folds into the same key
        .{ .path = "src/a.service.ts", .content =
        \\export function charge(amount: number, rate: number): number {
        \\  return Math.round(amount * rate) + Math.floor(amount / rate);
        \\}
        \\
        \\export const settle = (amount: number, rate: number): number => {
        \\  return Math.min(amount, rate) + Math.max(amount, rate);
        \\};
        \\
        \\export const makeCharge = function (amount: number, rate: number): number {
        \\  return Math.max(amount, rate) - Math.min(amount, rate);
        \\};
        \\
        \\function shadow(amount: number, rate: number): number {
        \\  return Math.round(amount - rate) * Math.floor(amount + rate);
        \\}
        \\
        \\export function outer(amount: number, rate: number): number {
        \\  function shadow(amount: number, rate: number): number {
        \\    return Math.round(amount - rate) * Math.floor(amount + rate);
        \\  }
        \\  return shadow(amount, rate);
        \\}
        \\
        \\export function alpha(amount: number, rate: number): number {
        \\  return Math.round(amount / rate) + Math.floor(amount * rate);
        \\}
        \\
        \\export const tiny = (): number => 1 + 1;
        \\
        \\export class Ledger {
        \\  charge(amount: number, rate: number): number {
        \\    return Math.round(amount * rate) + Math.floor(amount / rate);
        \\  }
        \\}
        \\
        },
        .{ .path = "src/b.service.ts", .content =
        \\export function charge(amount: number, rate: number): number
        \\{
        \\  return Math.round(amount
        \\    * rate) + Math.floor(amount / rate);
        \\}
        \\
        \\export const settle = (amount: number, rate: number): number =>
        \\{
        \\  return Math.min(amount,
        \\    rate) + Math.max(amount, rate);
        \\};
        \\
        \\export const makeCharge = (amount: number, rate: number): number => {
        \\  return Math.max(amount, rate) - Math.min(amount, rate);
        \\};
        \\
        \\export function beta(amount: number, rate: number): number {
        \\  return Math.round(amount / rate) + Math.floor(amount * rate);
        \\}
        \\
        \\export const tiny = (): number => 1 + 1;
        \\
        \\export class Ledger {
        \\  charge(amount: number, rate: number): number {
        \\    return Math.round(amount * rate) + Math.floor(amount / rate);
        \\  }
        \\}
        \\
        },
    }, &.{
        charge,
        settle,
        make_charge,
        alpha_round_here,
        alpha_floor_here,
        ledger_round_here,
        ledger_floor_here,
        split_charge,
        split_settle,
        arrow_charge,
        alpha_round_there,
        alpha_floor_there,
        ledger_round_there,
        ledger_floor_there,
    });
}

test "a body's text and its line come from its leftmost token, not from its own span" {
    const allocator = std.testing.allocator;
    // the detector reads an expression body's own start, and a chain's outermost node
    // begins at the last member rather than at the value the chain hangs off: this body
    // starts at `text` on line 2 while the node for the whole of it starts on line 4
    const first = try duplicateBodyRow(allocator, "src/a.service.ts", 2, "escapeText");
    defer allocator.free(first);
    const second = try duplicateBodyRow(allocator, "src/b.service.ts", 2, "escapeText");
    defer allocator.free(second);

    // the chain is the arrow's own expression body, so the site IS the body: the walk from the
    // site's parent never reaches it, and the detector does not suppress that shape either, so
    // the body rule and this rule both report it (measured)
    const escape_here = try duplicatedComputationRow(allocator, "src/a.service.ts", 2, "text .replaceAll(\"&\", \"&amp;\") .replaceAll(\"<\", \"&lt;\")", 1);
    defer allocator.free(escape_here);
    const escape_there = try duplicatedComputationRow(allocator, "src/b.service.ts", 2, "text .replaceAll(\"&\", \"&amp;\") .replaceAll(\"<\", \"&lt;\")", 1);
    defer allocator.free(escape_there);

    // the two files write the same bytes, so the text the keys hold is the same however the
    // body is read, and the line is the only thing this test can be about
    // a body read from
    // its own span reports line 4
    try probe.expectProject(.resilience, &.{
        .{ .path = "src/a.service.ts", .content =
        \\export const escapeText = (text: string): string =>
        \\  text
        \\    .replaceAll("&", "&amp;")
        \\    .replaceAll("<", "&lt;");
        \\
        },
        .{ .path = "src/b.service.ts", .content =
        \\export const escapeText = (text: string): string =>
        \\  text
        \\    .replaceAll("&", "&amp;")
        \\    .replaceAll("<", "&lt;");
        \\
        },
    }, &.{ first, escape_here, second, escape_there });
}

test "the body gate is the detector's own, and a body at it is a site" {
    const allocator = std.testing.allocator;
    // `atLimit`'s body collapses to exactly thirty characters and `underLimit`'s to twenty
    // five, so a gate moved in either direction reports the wrong pair: a gate at twenty
    // five adds two rows, one at thirty one drops two
    // `underLimit` is written with two spaces between its tokens on purpose
    // the gate is on
    // the COLLAPSED text, and a raw text the collapse brings under it is the only shape
    // that reaches that gate without the byte-length pre-test dropping it first
    const at_limit = try duplicateBodyRow(allocator, "src/a.service.ts", 1, "atLimit");
    defer allocator.free(at_limit);
    const also_at_limit = try duplicateBodyRow(allocator, "src/b.service.ts", 1, "atLimit");
    defer allocator.free(also_at_limit);

    try probe.expectProject(.resilience, &.{
        .{ .path = "src/a.service.ts", .content =
        \\export const atLimit = (value: number): number => value * value + value * 100000;
        \\export const underLimit = (value: number): number => value  *  value  +  value  *  2;
        \\
        },
        .{ .path = "src/b.service.ts", .content =
        \\export const atLimit = (value: number): number => value * value + value * 100000;
        \\export const underLimit = (value: number): number => value  *  value  +  value  *  2;
        \\
        },
    }, &.{ at_limit, also_at_limit });
}

test "a destructuring declarator whose value is a function is not a body" {
    // the detector reads a declaration's name with `ts.isIdentifier`, so a pattern's
    // declarator has no name and no site
    // its own body is long enough to be one, which is
    // what makes this a test of the identifier test rather than of the length gate
    try probe.expectProject(.resilience, &.{
        .{ .path = "src/a.service.ts", .content =
        \\const { handler } = (value: number): number => {
        \\  return value * 2 + value * 3 + value * 4;
        \\};
        \\
        },
        .{ .path = "src/b.service.ts", .content =
        \\const { handler } = (value: number): number => {
        \\  return value * 2 + value * 3 + value * 4;
        \\};
        \\
        },
    }, &.{});
}

test "a statement written twice is reported at every copy, and the literals the detector does not collect are not" {
    // every statement in these two files is deliberately paired with one other copy, so a
    // pair that reports nothing is a pair the detector's own guards excluded rather than one
    // that only appears once
    // the pairs that report:
    //   `SELECT id, name ...` is written twice, the second copy on a line of its own, which
    //     pins the line the token starts on rather than the statement's
    //   `SELECT id FROM padding` is written with leading whitespace once, which the leading
    //     `\s*` admits and the trim folds away
    //   `UPDATE tokens SET used = 1` is written with a `\n` escape once, which only the
    //     cooked value's collapse folds into the same key
    //   `DELETE FROM audit WHERE id = ?` is written in capitals twice, which is the
    //     detector's `i` flag: a case-sensitive match would call neither a statement
    //   `SELECT id FROM spaced` starts with a NO-BREAK SPACE once, which is `\s` rather
    //     than the ASCII whitespace set, and the collapse is what folds it for the key
    // the pairs that do not, each one a guard of the detector's own:
    //   a backtick literal with no substitution is a `StringLiteralLike` and not a
    //     `ts.isStringLiteral`, so the template and the quoted copy of the same text are
    //     one site and one site is no defect
    //   two copies of one statement that differ only in case key differently, because the
    //     keyword match is case-insensitive and the key is not
    //   `Selected rows ...` opens with the keyword and has no word boundary after it
    //   `remember to run SELECT ...` holds the keyword, which the `^` refuses anywhere but
    //     at the start
    const message = root.duplicated_statement_text;
    try probe.expectProject(.resilience, &.{
        .{ .path = "src/db/a.repo.ts", .content =
        \\export const listActive = "SELECT id, name FROM users WHERE active = ?";
        \\export const listAll =
        \\  "SELECT id, name FROM users WHERE active = ?";
        \\export const padded = "   SELECT id FROM padding";
        \\export const touched = "UPDATE tokens\nSET used = 1";
        \\export const template = `SELECT id FROM tpl_dup`;
        \\export const lowercased = "insert into audit values (?)";
        \\export const selectedLabel = "Selected rows for the report";
        \\export const narrated = "remember to run SELECT id FROM users";
        \\export const indented = "\u00a0SELECT id FROM spaced";
        \\export const audited = "DELETE FROM audit WHERE id = ?";
        \\
        },
        .{ .path = "src/db/b.repo.ts", .content =
        \\export const paddedAgain = "SELECT id FROM padding";
        \\export const touchedAgain = "UPDATE tokens SET used = 1";
        \\export const quoted = "SELECT id FROM tpl_dup";
        \\export const upper = "INSERT INTO audit values (?)";
        \\export const sameLabel = "Selected rows for the report";
        \\export const alsoNarrated = "remember to run SELECT id FROM users";
        \\export const alsoIndented = "SELECT id FROM spaced";
        \\export const auditedAgain = "DELETE FROM audit WHERE id = ?";
        \\
        },
    }, &.{
        "src/db/a.repo.ts:1: " ++ message,
        "src/db/a.repo.ts:3: " ++ message,
        "src/db/a.repo.ts:4: " ++ message,
        "src/db/a.repo.ts:5: " ++ message,
        "src/db/a.repo.ts:10: " ++ message,
        "src/db/a.repo.ts:11: " ++ message,
        "src/db/b.repo.ts:1: " ++ message,
        "src/db/b.repo.ts:2: " ++ message,
        "src/db/b.repo.ts:7: " ++ message,
        "src/db/b.repo.ts:8: " ++ message,
    });
}

/// the row a duplicated-computation finding produces, built from the table's message so a
/// wording change is one edit
fn duplicatedComputationRow(allocator: std.mem.Allocator, path: []const u8, line: u32, expression: []const u8, others: u32) ![]const u8 {
    const message = try duplicatedComputationMessage(allocator, expression, others);
    defer allocator.free(message);
    return std.fmt.allocPrint(allocator, "{s}:{d}: {s}", .{ path, line, message });
}

test "a computation written in two files is reported at each copy, at the expression's own line, and one under the gate is not" {
    const allocator = std.testing.allocator;
    // a chain's reported line is its leftmost token: the call's node begins at `slice` on
    // line 3 while the detector reports `remainder` on line 2. the two files write the chain
    // with different indentation, which the collapse folds into one key, and that key carries
    // the space the newline became
    const audit = try duplicatedComputationRow(allocator, "src/db/audit.repo.ts", 2, "remainder .slice(separatorIndex + 1)", 1);
    defer allocator.free(audit);
    const token = try duplicatedComputationRow(allocator, "src/db/token.repo.ts", 2, "remainder .slice(separatorIndex + 1)", 1);
    defer allocator.free(token);
    // three files writing one expression is two OTHER files on each row
    const first = try duplicatedComputationRow(allocator, "src/db/first.repo.ts", 1, "cursor.slice(offset + 1)", 2);
    defer allocator.free(first);
    const second = try duplicatedComputationRow(allocator, "src/db/second.repo.ts", 1, "cursor.slice(offset + 1)", 2);
    defer allocator.free(second);
    const third = try duplicatedComputationRow(allocator, "src/db/third.repo.ts", 1, "cursor.slice(offset + 1)", 2);
    defer allocator.free(third);

    try probe.expectProject(.resilience, &.{
        // every pair here writes its expression under a different name, so the sibling
        // duplicate-body family cannot own the row
        .{ .path = "src/db/audit.repo.ts", .content =
        \\export const tail = (remainder: string, separatorIndex: number): string =>
        \\  remainder
        \\    .slice(separatorIndex + 1);
        \\
        },
        .{ .path = "src/db/token.repo.ts", .content =
        \\export const rest = (remainder: string, separatorIndex: number): string =>
        \\  remainder
        \\        .slice(separatorIndex + 1);
        \\
        },
        .{ .path = "src/db/first.repo.ts", .content =
        \\export const first = (cursor: string, offset: number): string => cursor.slice(offset + 1);
        \\
        },
        .{ .path = "src/db/second.repo.ts", .content =
        \\export const second = (cursor: string, offset: number): string => cursor.slice(offset + 1);
        \\
        },
        .{ .path = "src/db/third.repo.ts", .content =
        \\export const third = (cursor: string, offset: number): string => cursor.slice(offset + 1);
        \\
        },
        // four descendants against a gate of seven, so the pair is no defect
        .{ .path = "src/services/tick.service.ts", .content =
        \\export const tick = (clock: Clock): number => clock.tick(limit);
        \\
        },
        .{ .path = "src/services/tock.service.ts", .content =
        \\export const tock = (clock: Clock): number => clock.tick(limit);
        \\
        },
    }, &.{ audit, token, first, second, third });
}

test "a construction and a template are sites of their own kind, and the walk counts the largest expression only" {
    const allocator = std.testing.allocator;
    // `new Foo(a)` is one `NewExpression` to typescript and a `call` under a `new` unary in
    // the tree, and the detector's `ts.isCallExpression` excludes it: the unary is the site
    const panel = try duplicatedComputationRow(allocator, "src/db/panel.repo.ts", 2, "new Panel(bounds.clamp(lower + 1))", 1);
    defer allocator.free(panel);
    const frame = try duplicatedComputationRow(allocator, "src/db/frame.repo.ts", 2, "new Panel(bounds.clamp(lower + 1))", 1);
    defer allocator.free(frame);
    // a template with substitutions is a `TemplateExpression`, and this one clears the gate
    const label = try duplicatedComputationRow(allocator, "src/gateway/label.service.ts", 1, "`${path}:${line}`", 1);
    defer allocator.free(label);
    const tag = try duplicatedComputationRow(allocator, "src/gateway/tag.service.ts", 1, "`${path}:${line}`", 1);
    defer allocator.free(tag);

    try probe.expectProject(.resilience, &.{
        .{ .path = "src/db/panel.repo.ts", .content =
        \\export const panel = (bounds: Bounds, lower: number): Panel =>
        \\  new Panel(bounds.clamp(lower + 1));
        \\
        },
        .{ .path = "src/db/frame.repo.ts", .content =
        \\export const frame = (bounds: Bounds, lower: number): Panel =>
        \\  new Panel(bounds.clamp(lower + 1));
        \\
        },
        .{ .path = "src/gateway/label.service.ts", .content =
        \\export const label = (path: string, line: number): string => `${path}:${line}`;
        \\
        },
        .{ .path = "src/gateway/tag.service.ts", .content =
        \\export const tag = (path: string, line: number): string => `${path}:${line}`;
        \\
        },
        // the outer call clears the gate and so does the one inside it, which is therefore no
        // site: the second file's own copy is then the only one the run sees, and one file is
        // no defect
        .{ .path = "src/db/outer.repo.ts", .content =
        \\export const mark = (offset: string, index: number): string =>
        \\  wrap(offset.slice(index + 1));
        \\
        },
        .{ .path = "src/db/inner.repo.ts", .content =
        \\export const inner = (offset: string, index: number): string =>
        \\  offset.slice(index + 1);
        \\
        },
    }, &.{ panel, frame, label, tag });
}

test "a site inside a body the duplicate-body rule already reports is silent, and a site that is the body itself is not" {
    const allocator = std.testing.allocator;
    // the block body is written in two files, so the body rule owns it: the computation inside
    // is the same line of the same code and this rule stays quiet about both copies
    const trim_here = try duplicateBodyRow(allocator, "src/services/tail.service.ts", 1, "trim");
    defer allocator.free(trim_here);
    const trim_there = try duplicateBodyRow(allocator, "src/services/rest.service.ts", 1, "trim");
    defer allocator.free(trim_there);
    // and a body the run collects in this file ALONE is no reason to stay quiet
    const audit_site = try duplicatedComputationRow(allocator, "src/services/audit.service.ts", 2, "marker.slice(offset + 1)", 1);
    defer allocator.free(audit_site);
    const ledger_site = try duplicatedComputationRow(allocator, "src/services/ledger.service.ts", 2, "marker.slice(offset + 1)", 1);
    defer allocator.free(ledger_site);
    // an expression body IS the site, so the walk from the site's parent never reaches it and
    // the detector does not suppress that shape either: this pair reports both rules' rows
    const rate_here = try duplicateBodyRow(allocator, "src/services/rate.service.ts", 2, "rate");
    defer allocator.free(rate_here);
    const rate_there = try duplicateBodyRow(allocator, "src/services/pace.service.ts", 2, "rate");
    defer allocator.free(rate_there);
    const rate_site_here = try duplicatedComputationRow(allocator, "src/services/rate.service.ts", 2, "position.slice(anchorIndexValue + 1)", 1);
    defer allocator.free(rate_site_here);
    const rate_site_there = try duplicatedComputationRow(allocator, "src/services/pace.service.ts", 2, "position.slice(anchorIndexValue + 1)", 1);
    defer allocator.free(rate_site_there);

    try probe.expectProject(.resilience, &.{
        .{ .path = "src/services/tail.service.ts", .content =
        \\export const trim = (pointer: string, segment: number): string => {
        \\  return pointer.slice(segment + 1);
        \\};
        \\
        },
        .{ .path = "src/services/rest.service.ts", .content =
        \\export const trim = (pointer: string, segment: number): string => {
        \\  return pointer.slice(segment + 1);
        \\};
        \\
        },
        .{ .path = "src/services/audit.service.ts", .content =
        \\export const audit = (marker: string, offset: number): string => {
        \\  return marker.slice(offset + 1);
        \\};
        \\
        },
        .{ .path = "src/services/ledger.service.ts", .content =
        \\export const ledger = (marker: string, offset: number): string => {
        \\  return marker.slice(offset + 1);
        \\};
        \\
        },
        .{ .path = "src/services/rate.service.ts", .content =
        \\export const rate = (position: string, anchorIndexValue: number): string =>
        \\  position.slice(anchorIndexValue + 1);
        \\
        },
        .{ .path = "src/services/pace.service.ts", .content =
        \\export const rate = (position: string, anchorIndexValue: number): string =>
        \\  position.slice(anchorIndexValue + 1);
        \\
        },
    }, &.{
        trim_here,
        trim_there,
        audit_site,
        ledger_site,
        rate_here,
        rate_site_here,
        rate_there,
        rate_site_there,
    });
}

test "a smoke module is no site to the run or to itself, and one file counts once" {
    const allocator = std.testing.allocator;
    const lower = try duplicatedComputationRow(allocator, "src/db/window.repo.ts", 1, "window.slice(offset + 1)", 1);
    defer allocator.free(lower);
    const upper = try duplicatedComputationRow(allocator, "src/db/upper.repo.ts", 1, "window.slice(offset + 1)", 1);
    defer allocator.free(upper);

    try probe.expectProject(.resilience, &.{
        // the detector skips a `.smoke.ts` module when it builds the index and again when it
        // produces rows, so this pair is silent: were the smoke module's site counted, the
        // other file's own copy would be a second file and the row would appear
        .{ .path = "src/db/quiet.repo.smoke.ts", .content =
        \\export const silent = (span: string, segment: number): string =>
        \\  span.slice(segment + 1);
        \\
        },
        .{ .path = "src/db/quiet.repo.ts", .content =
        \\export const audible = (span: string, segment: number): string =>
        \\  span.slice(segment + 1);
        \\
        },
        // one file that writes the same expression twice holds one copy of the defect, not
        // two: the count is of files
        .{ .path = "src/db/repeat.repo.ts", .content =
        \\export const alpha = (handle: string, index: number): string => handle.slice(index + 1);
        \\export const beta = (handle: string, index: number): string => handle.slice(index + 1);
        \\
        },
        // the control pair, so a run that reached no site at all cannot pass this test
        .{ .path = "src/db/window.repo.ts", .content =
        \\export const lower = (window: string, offset: number): string => window.slice(offset + 1);
        \\
        },
        .{ .path = "src/db/upper.repo.ts", .content =
        \\export const upper = (window: string, offset: number): string => window.slice(offset + 1);
        \\
        },
    }, &.{ lower, upper });
}

/// the row a renamed-copy finding produces, built from the table's message so a wording change
/// is one edit
fn renamedDuplicateBodyRow(
    allocator: std.mem.Allocator,
    path: []const u8,
    line: u32,
    name: []const u8,
    sites: u32,
    files: u32,
    other_names: []const []const u8,
    example: []const u8,
) ![]const u8 {
    const listed = try std.mem.join(allocator, ", ", other_names);
    defer allocator.free(listed);
    const message = try std.fmt.allocPrint(allocator, root.renamed_duplicate_body, .{ name, sites, files, listed, example });
    defer allocator.free(message);
    return std.fmt.allocPrint(allocator, "{s}:{d}: {s}", .{ path, line, message });
}

test "a body copied into another file under a new name is reported at each copy, at the body's own line" {
    const allocator = std.testing.allocator;
    const here = try renamedDuplicateBodyRow(allocator, "src/lib/a.util.ts", 2, "isMessageWithId", 2, 2, &.{"isChannelWithId"}, "src/lib/b.util.ts");
    defer allocator.free(here);
    const there = try renamedDuplicateBodyRow(allocator, "src/lib/b.util.ts", 2, "isChannelWithId", 2, 2, &.{"isMessageWithId"}, "src/lib/a.util.ts");
    defer allocator.free(there);

    try probe.expectProject(.resilience, &.{
        // the declaration's name sits on the first line and its body begins on the second, so
        // the row lands on the body's own start rather than on the declaration's
        .{ .path = "src/lib/a.util.ts", .content =
        \\export const isMessageWithId =
        \\  (value: unknown): boolean => {
        \\    return typeof value === "object" && typeof value !== "undefined";
        \\  };
        \\
        },
        .{ .path = "src/lib/b.util.ts", .content =
        \\export const isChannelWithId =
        \\  (value: unknown): boolean => {
        \\    return typeof value === "object" && typeof value !== "undefined";
        \\  };
        \\
        },
    }, &.{ here, there });
}

test "a pair that keeps one name belongs to the accepted rule, and a body under the gate or alone in one file belongs to neither" {
    const allocator = std.testing.allocator;
    const charge_here = try duplicateBodyRow(allocator, "src/lib/charge.util.ts", 1, "charge");
    defer allocator.free(charge_here);
    const charge_there = try duplicateBodyRow(allocator, "src/lib/ledger.util.ts", 1, "charge");
    defer allocator.free(charge_there);

    try probe.expectProject(.resilience, &.{
        // two names over one body in ONE file is a group of one file, so nothing outside it
        // writes the body, whatever it is called
        .{ .path = "src/lib/solo.util.ts", .content =
        \\export const alpha = (value: unknown): boolean => {
        \\  return typeof value === "object" && typeof value !== "undefined";
        \\};
        \\export const beta = (value: unknown): boolean => {
        \\  return typeof value === "object" && typeof value !== "undefined";
        \\};
        \\
        },
        // a body under thirty collapsed characters is no group at all, under any name
        .{ .path = "src/lib/tiny.util.ts", .content =
        \\export const tiny = (): number => 1 + 1;
        \\
        },
        .{ .path = "src/lib/minor.util.ts", .content =
        \\export const minor = (): number => 1 + 1;
        \\
        },
        // one name across two files is the accepted body rule's own case: the name is part of
        // its key, and this rule is the blind spot beside that key rather than a second
        // opinion on it
        .{ .path = "src/lib/charge.util.ts", .content =
        \\export const charge = (amount: number, rate: number): number => {
        \\  return (amount * rate) / (rate + amount + 1);
        \\};
        \\
        },
        .{ .path = "src/lib/ledger.util.ts", .content =
        \\export const charge = (amount: number, rate: number): number => {
        \\  return (amount * rate) / (rate + amount + 1);
        \\};
        \\
        },
    }, &.{ charge_here, charge_there });
}

test "a renamed copy whose body holds a computation the accepted rule already reports stays quiet" {
    const allocator = std.testing.allocator;
    // the site IS the body here: an arrow's expression body is the expression itself, and the
    // detector's coverage walk begins at the body node rather than at its children
    const blessed = try duplicatedComputationRow(allocator, "src/db/blessed.repo.ts", 2, "Math.floor((amount * rate) / (PercentScale * PercentScale))", 1);
    defer allocator.free(blessed);
    const credited = try duplicatedComputationRow(allocator, "src/db/credited.repo.ts", 2, "Math.floor((amount * rate) / (PercentScale * PercentScale))", 1);
    defer allocator.free(credited);
    // this pair's site sits inside a block body, one level below the body the renamed rule
    // groups
    const panel = try duplicatedComputationRow(allocator, "src/db/panel.repo.ts", 2, "Math.round(amount * rate)", 1);
    defer allocator.free(panel);
    const frame = try duplicatedComputationRow(allocator, "src/db/frame.repo.ts", 2, "Math.round(amount * rate)", 1);
    defer allocator.free(frame);

    try probe.expectProject(.resilience, &.{
        .{ .path = "src/db/blessed.repo.ts", .content =
        \\export const resolveBlessedAmount = (amount: number, rate: number): number =>
        \\  Math.floor((amount * rate) / (PercentScale * PercentScale));
        \\
        },
        .{ .path = "src/db/credited.repo.ts", .content =
        \\export const resolveBlessedCreditedAmount = (amount: number, rate: number): number =>
        \\  Math.floor((amount * rate) / (PercentScale * PercentScale));
        \\
        },
        .{ .path = "src/db/panel.repo.ts", .content =
        \\export const alpha = (amount: number, rate: number): number => {
        \\  return Math.round(amount * rate);
        \\};
        \\
        },
        .{ .path = "src/db/frame.repo.ts", .content =
        \\export const beta = (amount: number, rate: number): number => {
        \\  return Math.round(amount * rate);
        \\};
        \\
        },
    }, &.{ blessed, credited, panel, frame });
}

test "a smoke module contributes no copy to the grouping and reports no row of its own" {
    const allocator = std.testing.allocator;
    const quiet = try renamedDuplicateBodyRow(allocator, "src/lib/quiet.util.ts", 1, "isQuietMessage", 2, 2, &.{"isQuietChannel"}, "src/lib/other.util.ts");
    defer allocator.free(quiet);
    const other = try renamedDuplicateBodyRow(allocator, "src/lib/other.util.ts", 1, "isQuietChannel", 2, 2, &.{"isQuietMessage"}, "src/lib/quiet.util.ts");
    defer allocator.free(other);

    try probe.expectProject(.resilience, &.{
        // the smoke module writes the same body under a third name: were it counted, the pair
        // beside it would read three files across three names, and were it judged, it would
        // report a row of its own
        .{ .path = "src/lib/quiet.util.smoke.ts", .content =
        \\export const isQuietRecord = (value: unknown): boolean => {
        \\  return typeof value === "object" && typeof value !== "undefined";
        \\};
        \\
        },
        .{ .path = "src/lib/quiet.util.ts", .content =
        \\export const isQuietMessage = (value: unknown): boolean => {
        \\  return typeof value === "object" && typeof value !== "undefined";
        \\};
        \\
        },
        .{ .path = "src/lib/other.util.ts", .content =
        \\export const isQuietChannel = (value: unknown): boolean => {
        \\  return typeof value === "object" && typeof value !== "undefined";
        \\};
        \\
        },
    }, &.{ quiet, other });
}

test "coverage reaches a body above the one the site sits in, and a nested body is no body of this rule's" {
    const allocator = std.testing.allocator;
    // the duplicated expression sits inside `inner`, a body both files declare under ONE name,
    // so the accepted body rule owns those two rows and the sibling computation rule stays
    // quiet. the OUTER bodies are the renamed pair's, and the detector's own walk from the
    // outer body descends through the nested declaration to the expression, which is what marks
    // them covered: a walk that stopped at the innermost body would report the pair as well
    const inner_here = try duplicateBodyRow(allocator, "src/db/nested.repo.ts", 2, "inner");
    defer allocator.free(inner_here);
    const inner_there = try duplicateBodyRow(allocator, "src/db/outer.repo.ts", 2, "inner");
    defer allocator.free(inner_there);

    try probe.expectProject(.resilience, &.{
        .{ .path = "src/db/nested.repo.ts", .content =
        \\export const outerOne = (amount: number, rate: number): number => {
        \\  const inner = (value: number): number => {
        \\    return Math.round(value * rate);
        \\  };
        \\  return inner(amount) + 1;
        \\};
        \\
        },
        .{ .path = "src/db/outer.repo.ts", .content =
        \\export const outerTwo = (amount: number, rate: number): number => {
        \\  const inner = (value: number): number => {
        \\    return Math.round(value * rate);
        \\  };
        \\  return inner(amount) + 1;
        \\};
        \\
        },
    }, &.{ inner_here, inner_there });
}

// the absence rule and the one file it lets through. the pattern grimuah ships
// has to name `undefined` to lift one into an Outcome, so `lib/outcome.ts` is
// exempt and the exemption is that file rather than its surface: `lib` is a
// source root like any other

test "undefined is reported wherever it names an absence, and only the shipped pattern is exempt" {
    const in_value = std.fmt.comptimePrint("1: {s}", .{root.undefined_literal});
    const in_type = std.fmt.comptimePrint("1: {s}", .{root.undefined_literal});
    const in_first_property = std.fmt.comptimePrint("1: {s}", .{root.undefined_literal});
    const in_second_property = std.fmt.comptimePrint("2: {s}", .{root.undefined_literal});

    // a comparison against it, which is the check the pattern replaces
    try probe.expect(.resilience, "src/probe/absent.ts",
        \\export const gone = (value: string): boolean => value === undefined;
        \\
    , &.{in_value});

    // a union member, so a type position is in scope
    try probe.expect(.resilience, "src/probe/absent.ts",
        \\export type MaybeText = string | undefined;
        \\
    , &.{in_type});

    // a property name, so `o.undefined` and `{ undefined: 1 }` are both the token
    try probe.expect(.resilience, "src/probe/absent.ts",
        \\export const holder = { undefined: 1 };
        \\export const read = holder.undefined;
        \\
    , &.{ in_first_property, in_second_property });

    // a string and a comment never reach the token stream
    try probe.expect(.resilience, "src/probe/absent.ts",
        \\// undefined is not reported here
        \\export const word = "undefined";
        \\
    , &.{});

    // the shipped pattern is exempt, and a project's own file in the same
    // surface is not
    const with_lib = config.Config{
        .surfaces = &.{},
        .layers = probe.only(.resilience),
        .rootLib = .{ .enabled = true, .path = "lib" },
    };
    try probe.expectConfigured(&with_lib, &.{
        .{ .path = "lib/outcome.ts", .content =
        \\export const lift = (value: string | undefined, reason: string): string =>
        \\  value === undefined ? reason : value;
        \\
        },
    }, &.{});
    const in_own_file = std.fmt.comptimePrint("lib/own.ts:1: {s}", .{root.undefined_literal});
    try probe.expectConfigured(&with_lib, &.{
        .{ .path = "lib/own.ts", .content =
        \\export const gone = (value: string): boolean => value === undefined;
        \\
        },
    }, &.{in_own_file});

    // a config without a root lib exempts nothing, so the same path reports
    const without_lib = config.Config{
        .surfaces = &.{},
        .layers = probe.only(.resilience),
    };
    const in_unexempted_pattern = std.fmt.comptimePrint("lib/outcome.ts:1: {s}", .{root.undefined_literal});
    try probe.expectConfigured(&without_lib, &.{
        .{ .path = "lib/outcome.ts", .content =
        \\export const gone = (value: string): boolean => value === undefined;
        \\
        },
    }, &.{in_unexempted_pattern});
}

// the two `?` forms the type model cannot reach on its own: an object type member
// whose `?` decorates a call signature rather than a property, and a class member,
// which lives in a container the model never reads

test "an optional method signature and an optional class member are reported, and the forms around them are not" {
    const source =
        \\export type Handlers = {
        \\  readonly onReady?(count: number): void;
        \\  readonly onDone(count: number): void;
        \\};
        \\
        \\export class Client {
        \\  readonly label?: string;
        \\  readonly name: string = "";
        \\  ready?(): void {}
        \\  stop(): void {}
        \\}
        \\
    ;
    const method_message = "This method is optional. Make it required and implemented on every path, or model the states as a discriminated union.";
    const member_message = "This class member is optional. Initialise or implement it where the class is constructed, or model the states as a discriminated union.";
    try probe.expect(.resilience, "probe.ts", source, &.{
        "2: " ++ method_message,
        // the class field, reported where the member starts
        "7: " ++ member_message,
        // and the class method, same rule, same message
        "9: " ++ member_message,
    });
}

test "a class member modifier is reported with the member, and a class with no optional member is quiet" {
    const member_message = "This class member is optional. Initialise or implement it where the class is constructed, or model the states as a discriminated union.";
    try probe.expect(.resilience, "probe.ts",
        \\export class Client {
        \\  private static readonly cache?: Map<string, string>;
        \\  async load?(): Promise<string> {
        \\    return "ready";
        \\  }
        \\}
        \\
    , &.{
        // the modifier comes first, so that is the token the row names
        "2: " ++ member_message,
        "3: " ++ member_message,
    });
}
