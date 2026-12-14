# architecture config examples

`architecture.config.json` at the root of a project is the whole architecture: the surfaces, the layers, and the narrow switches under both

each file here is a complete config, not a fragment, so any one of them can be copied over a project's own `architecture.config.json` as it stands

| file | the case |
| --- | --- |
| `all-layers-on.json` | the config the `default` preset scaffolds, with nothing switched off |
| `some-rules-off.json` | three rules named off while their layers stay on |
| `one-boundary-exempt.json` | one rule carved out of the files that talk to a third party |
| `one-layer-off.json` | a whole layer off, with a rule inside it named `true` |

every layer is `true` and every rule is on by default

`grimuah init` writes a config with all four layers enabled and no `rules` block at all, because a rule the `rules` object omits keeps running

so the config a fresh project gets needs no rule keys to run all 59 rules

deprecated no-op compatibility entries never report findings, whatever their toggles say

## some rules off

the `rules` object turns a single rule off by name, and the layer it belongs to stays on

`some-rules-off.json` keeps `switch-statement`, `max-file-lines` and `nested-ternary` off and leaves the rest of the cosmetic and resilience layers running, so the project still gets `null-literal`, `throw-statement`, and the rest of the resilience and behavioural rules

`grimuah rules` prints the name every rule is switched with, and [RULES.md](../../RULES.md#turning-a-single-rule-off) has the full toggle story

## one boundary carved out

a toggle is all or nothing, and one rule cannot be right about a whole tree and about the one file that talks to a third party

`null-literal` is the case this was written for, because a database driver and `RegExp.exec` hand back `null`

`one-boundary-exempt.json` names `null-literal` plus the two paths it may not report in, and the rule still runs everywhere else

a path names a file or a directory, and a directory covers every file under it

all three fields are required, and the reason is not decoration: the next reader is the person deciding whether the carve-out is still true

a carve-out that covers no file in the run is reported by `stale-exemption`, so a file that moved cannot leave the rule reading as silenced while it applies to everything again

[RULES.md](../../RULES.md#carving-a-rule-out-of-one-boundary) has the rest

## a whole layer off

a layer is the gate and a rule only narrows it

turning a layer off silences every rule inside it, and a rule named `true` inside a disabled layer stays off

`one-layer-off.json` turns `behavioural` off and names `throw-statement` back on, and that rule still does not run, because the layer is the outer switch

set the layer back to `true` to turn the rule on

the schema requires all four layer keys

the hygiene layer has no key at all, so it runs whenever the engine runs, and `rules` is the only switch over its rules

## the schema

[architecture.schema.json](../../src/architecture.schema.json) validates every file here at authoring time and autocompletes the keys in an editor

the same schema is written into every scaffolded project

`grimuah check` refuses a config that does not validate, before any rule runs
