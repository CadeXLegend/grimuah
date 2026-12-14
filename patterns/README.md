# patterns

worked examples of how a surface is composed, kept as living documentation rather
than generated output. nothing here is copied by `grimuah init`, and nothing here
is part of the scaffold's contract with a project.

read `services/` top to bottom. it holds every resident type one surface can carry,
in the order a module tends to need them:

| file | role |
| --- | --- |
| `accounts.config.ts` | a frozen vocabulary and its derived type, so no literal is retyped elsewhere |
| `accounts.types.ts` | the contract, type-only, no runtime value |
| `accounts.regex-patterns.ts` | documented patterns, one JSDoc block per member |
| `accounts.service.ts` | the implementation, importing all three |
| `accounts.spec.ts` | the test for the implementation |

the naming is the convention, not decoration: the module is `accounts.service.ts`,
so its siblings are `accounts.types.ts`, `accounts.config.ts`,
`accounts.regex-patterns.ts` and `accounts.spec.ts`. the stem before the first dot
is the name the four declaration modules share.

every innate member, including `.regex-patterns.ts`, is legal in every surface, so
this set moves to `components/`, `pages/`, `db/` or a surface of your own with only
the behaviour suffix changing.

## what the compiler checks

`patterns/**/*.ts` is in the repository `tsconfig.json`, so these files are
typechecked with everything else. a pattern that stops compiling is a broken
example, which is the only way documentation stays honest.

the one exception is `accounts.spec.ts`, excluded from that include because the
repository carries no `@types/node` and the test imports `node:test`. run it with:

    node --test patterns/**/*.spec.ts

## what to copy

copy the shape, not the file names. the rules behind the shape:

- a config file holds data, never a function
- a vocabulary is a frozen object with a same-named derived type
- a type module exports types only
- a regex module documents every pattern above the member that holds it
- the implementation module names the vocabulary instead of repeating its strings
