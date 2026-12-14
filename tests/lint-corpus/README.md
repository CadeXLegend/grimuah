# lint-corpus

verification fixtures for the native rule engine in `src/lint.zig`.

## current vocabulary policy

`enum-declaration` rejects executable TypeScript `enum` and `const enum` declarations.
Const objects with `as const` and type-only literal unions are allowed.
The object remains at runtime, while `as const` and types erase.
`Object.freeze` is optional for shallow runtime immutability.
A type-only union requires no runtime object.

`constant-object-placement` is a structural warning for named runtime vocabularies.
It uses the existing `config_weight >= 4` threshold or an existing matching sibling `.config.ts`.
A neighbor's config does not open that gate.

`as-const`, `literal-union-enum`, and `enum-placement` are DEPRECATED NO-OP compatibility IDs.
Existing toggles and exemptions parse, but cannot disable either new rule.

Keep intentional enum-negative fixtures and historical examples intact.
Ambient third-party contracts and Zig enums are not executable TypeScript enum declarations.
The policy does not require removal of every occurrence of the word `enum`.

## fixture history

The following notes describe fixture history, including the old oracle verdicts.
Historical row counts do not define current findings for the deprecated rules.

Every file here is deliberately violating or deliberately clean. The original fixtures
pin specific edge cases of biome 2.5.11's plugin semantics: em-dash / `let` /
`switch` are dead rules, `null` matches property names and type positions but
never strings or regexes, `as any` matches the type the cast names (`as any`,
`as any[]`, `as any | T`) while `: any` annotations stay out, chained casts need
nesting with no parenthesis between them, `const ... = { ... } as const`
tolerates a binding pattern but not a type annotation, `catch (e: unknown)` is
never flagged while `catch (e)` is, jsx text is never matched but jsx expression
containers are, and import aliases (`import { a as b }`) are not casts. the proxy
re-export ban covers `export { a } from` and `export * from`, and a local
`export { a }` is not a re-export at all.

`tests/oracle/check.sh` copies this directory into a scratch `grimuah init`
project and diffs the findings against `tests/oracle/lint-corpus.tsv`, the rows
biome's plugin engine validated on 2026-09-12. it deletes the scaffold's three
surface directories first, so the run also records three structural rows: the
warning a surface whose directory is absent produces. do not tidy these files,
their shape is the test.

`asany-arr.ts`, `asany-union.ts`, `d-as-union.ts`, `reexport-star.ts` and
`reexport-star-namespace.ts` report against that 2026-09-12 snapshot on purpose.
they used to pin the two narrow matchers the plugin era had, where `as any[]`
escaped the `as any` ban and `export * from` escaped the proxy re-export ban, and
the rule research records both as defects: a ban whose matcher is narrower than
its own message. the snapshot's rows for them were extended rather than
re-recorded, so every other row still carries biome's verdict.

the largest real-code coverage came from the synthetic bench repos plus a
`sleepy` overlay, both filtered through biome while biome was the oracle. those
harnesses went with biome; the committed corpora are what still replay.

the 12 rules ported from the rule research (the catalogue at commit `4a390e5`) have fixtures here
too: `await-in-loop.ts`, `boolean-flag-argument.ts`,
`config-declares-data-only.config.ts`, `cyclomatic-complexity.ts`,
`for-of-accumulation.ts`, `if-chain-dispatch.ts`, `lowercase-copy.config.ts`,
`max-file-lines.ts`, `max-function-lines.ts`, `max-parameters.ts`,
`nested-ternary.ts` and `unbounded-collection-read.ts`
each one trips its rule and pins the shapes that rule must leave alone, and the
two named `.config.ts` are the pair whose rules read the file's own name

`undocumented-regex-pattern.regex-patterns.ts` pins the JSDoc requirement added
after that catalogue: a block above the declaration, a multiline block, and a
block on each table member all pass, while a bare pattern, an empty block, an
empty gutter and a `//` line comment all report. the fixture keeps a documented
member ahead of a bare one, because the boundary that decides what counts as
above the pattern is the comma as well as the statement end

`require-enum-over-literal-union.service.ts` retains its historical filename.
The former rule read the `<name>.<kind>.ts` suffix as part of its scope.
The compatibility ID `literal-union-enum` now reports nothing. Type-only literal unions are allowed.

`require-enum-in-config-file.repo.ts` also retains its historical filename.
The former placement rule read that suffix and the copied `src/probe/<name>` path.
Its historical finding targeted the exported enum, not the unexported, ambient-module, or bare-block declarations.
The old tests also covered `export declare enum`, a separate-line `export`, and `export const enum`.
These shapes remain useful parser and negative-test examples, not guidance to move executable enums into config.
The compatibility ID `enum-placement` now reports nothing.
Executable declarations belong to `enum-declaration`, regardless of placement or export status.
Ambient third-party contracts remain distinct from executable declarations.

`no-optional-properties.ts` also pins the two type positions the parser does not
model, so the fixture fails if the reader stops reaching them: an optional
property inside an `as` assertion's type, and one inside a `declare module` block

`readonly-collection-signatures.ts` pins the array shapes the rule must tell
apart, which a token extent does not distinguish on its own: an array, an
indexed access, a tuple, a union that names one, a function type that returns
one, a conditional type and a type predicate. fourteen rows in the oracle come
from fixtures that pin another rule and hold a mutable array incidentally, in a
parameter or a return type

`readonly-type-members.ts` pins the rule's own narrowing as written: a property of
a type literal is reported and a property of an interface is not, because the
detector walks `TypeLiteral` nodes only. seven more rows come from fixtures that
pin another rule and hold a mutable type literal incidentally, in a cast or a
parameter

`shared-type-placement.repo.ts` and `consumer/uses-shared-type.util.ts` are the only
fixtures in two directories, which is what a rule about a declaration consumed from
another directory needs: the consumer sits under `src/probe/consumer`, so its import
of the declaration crosses a boundary. the declaration module is the one judged, and
its row names `shared-type-placement.types.ts`, the file name minus its kind

`no-import-cycles-a.repo.ts` and `no-import-cycles-b.repo.ts` are one of the corpus's
three pairs: a cycle needs two files, and the two import each other so the run has to read
both before either can be judged. each one's row lands on its own import statement,
and the pair is the only place the corpus reaches the project pass from a fixture
rather than from a single file

`duplicate-function-body/first.ts` and `duplicate-function-body/second.ts` are
another pair, and the boundary the duplicate-body rule needs: it keys on a declaration's
name beside its collapsed body, so it can only fire across two files that declare the
same thing. the first writes the body on one line and the second splits it and puts the
`{` on a line of its own, which pins both the whitespace collapse and the body's own
line as the reported one. five more fixtures pin another rule and hold an identical
named body incidentally, which is what their own rows are not: `barecatch.ts` and
`barecatch-ws.ts` are byte-identical files, and `c-return-bare.ts`,
`handled-catch-multiline.ts` and `handled-return-bare.ts` declare `f` three times over
with one body between them. those five carry five of the rule's seven rows, and the pair
above carries the other two

`no-export-without-consumer.repo.ts` carries a suffix for the corpus's own reason:
the rule reads the suffixed-module convention, `<name>.<kind>.ts`, rather than a
directory, so only a suffixed fixture is judged at all. its two rows land on the
declared names rather than on the `export` keyword, and the run is the whole
directory, so a name any sibling fixture spells counts as a consumer. fourteen more
rows come from suffixed fixtures that pin another rule and hold an unfollowed export
incidentally: `config-declares-data-only.config.ts`, `lowercase-copy.config.ts`,
`require-enum-in-config-file.repo.ts`, `require-enum-over-literal-union.service.ts`
and `consumer/uses-shared-type.util.ts`

`asany-param.ts`, `asany-type.ts` and the annotation in `asany-union.ts` used to
pin the silence of `: any`: the plugin era warned on it, biome's recommended set
owned it, and the native engine reported nothing at all for an annotation. the
`any` type ban replaced that silence, so those files carry its rows as well as
the rows that were already there, and `any-type.ts` pins the shapes it reads
(`any[]`, `Array<any>`, a return annotation) against the names it must not
(`named.any`, `{ any: "any" }`)

`no-duplicated-statement-text.ts` is the statement-text rule's only fixture, and it is
the corpus's one fixture that needs no second file: the rule counts OCCURRENCES rather
than distinct files, so a single module that writes the same statement twice is the whole
defect. the two copies also disagree on how they are written, one on a single line and one
across three with `\n` escapes and indentation, which is the collapse's half of the rule:
the two key the same only after the escapes cook and the whitespace folds. both rows land
on the literal's own line rather than on the call that prepares it

`duplicated-user-facing-copy/first.ts`, `second.ts` and `third.ts` are the corpus's
three-file fixture, and the rule is the reason: it counts DISTINCT FILES rather than
occurrences, and its threshold is three, so a pair of files reports nothing at all. the
sentence the three share reports one row per file, at the literal's own line, and the
second sentence the fixture holds is written into two of the three on purpose, which is
the exclusion that pair pins. the two entries each file holds sit under the config bar,
so the historical rows name a named constant rather than a `.config.ts`.
The current copy rules share the config gate with `constant-object-placement`

`no-repeated-inline-copy.ts` is the corpus's only single-file copy fixture, and the
sentence it holds is written twice inside the one module on purpose: this rule's verdict
is the file's, so no second file takes part in it. the sentence is deliberately one no
other fixture writes, because the cross-file copy rule counts distinct files and would
report on this one too

`literal-duplicating-config-value.config.ts` and `literal-duplicating-config-value.ts`
are the corpus's only same-stem pair BEYOND the two `.config.ts` fixtures that already
exist, and they are the fourth literal rule's whole world: the config declares the values,
the consumer retypes two of them and names one nothing declares, and the rule pairs the two
by the consuming file's own path minus `.ts`. the config's name is what makes the pair work:
a config is read as the sibling of the one module whose name it shares, so a directory
neighbour's values never match. the pair also carries three rows between them, not two: the
config's enum is exported and the consumer does not name it yet, which is the defect the
rule describes rather than a separate one

`duplicated-computation/first.ts` and `second.ts` are the corpus's third pair, and the gate is
what needs two files: the rule asks a call, a `new` or a template for the number of TypeScript
descendants below it and reports from seven, which the pair clears at exactly seven

the two halves break the chain before `.slice` and indent the continuation differently, which
pins the reader's two halves at once: the reported line is `remainder`'s, where the detector's
`getStart()` lands rather than where the front-end's span of the call begins, and the
indentation the halves disagree about is what the collapse folds into the one key both rows
carry

the pair reports nothing beyond those two rows, and the sites `duplicate-function-body/first.ts`
and `second.ts` hold between them (`Math.round(amount * rate)` and `Math.floor(amount / rate)`,
both over the gate) report nothing either, because the body they sit in is one the duplicate-body
rule already owns: that is this fixture's half of the suppression

`renamed-duplicate-body/first.ts` and `second.ts` are the renamed body rule's pair: the two
bodies are byte-identical while the declarations keep different names, which is exactly what
the accepted body rule's key cannot see, because that key is the name beside the body. the
first writes its body on the declaration's own line and the second puts the `{` on the next
line, so the two rows also pin the collapse and the body's own line as the reported one. the
pair reports two rows and no other fixture gains one: a pair that keeps one name belongs to the
accepted rule, and no fixture here holds a renamed copy incidentally

the pair's body deliberately holds no call, construction or template: a renamed pair whose body
holds one is the coverage the computation rule already claims, and that shape is pinned by the
rule's own unit test rather than by a fixture whose rows would say two things at once
