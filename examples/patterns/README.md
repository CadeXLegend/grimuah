# patterns

examples of each pattern illustrated in its residents

read `services/` in order, since it holds every resident type one surface can carry

| file | role |
| --- | --- |
| `accounts.config.ts` | a frozen vocabulary and its derived type |
| `accounts.types.ts` | the contract, type-only |
| `accounts.regex-patterns.ts` | documented patterns, one JSDoc block per member |
| `accounts.service.ts` | the implementation, importing the three above and `lib/outcome.ts` |
| `accounts.spec.ts` | the test |

`accounts.service.ts` is the module, and its declaration siblings are `accounts.config.ts`, `accounts.types.ts`, `accounts.regex-patterns.ts` and `accounts.spec.ts`, named by the stem before the first dot

`close` and `findAccount` return an `Outcome`, and the spec covers a success and a failure branch

`lib/outcome.ts` is the failure channel `grimuah init` writes into a project, copied into `examples/patterns/lib/` so the import reads the same way it does in a real tree, and `zig build test` fails when the copy and the shipped template differ

every innate member, including `.regex-patterns.ts`, is legal in every surface, so the same set works in `components/`, `pages/`, `db/` or a surface of your own, with only the behaviour suffix changing

## what the compiler checks

`examples/patterns/**/*.ts` is in the repository `tsconfig.json` and is typechecked with everything else

`accounts.spec.ts` is excluded from that include, because the repository carries no `@types/node` and the test imports `node:test`, so run it directly

```
node --test examples/patterns/**/*.spec.ts
```

## the rules these files follow

- a config file declares data and no functions
- a vocabulary is a frozen object with a same-named derived type
- a type module exports types only
- a regex module documents every pattern above the member that holds it
- a failure leaves a module as an `Outcome`
