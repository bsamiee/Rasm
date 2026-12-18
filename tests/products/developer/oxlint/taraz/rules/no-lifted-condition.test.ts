import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-lifted-condition', {
    valid: [
        { name: 'allows an effectful condition or predicate reading its input', code: `import { Effect, Option } from 'effect'; export const a = Effect.when(run, isReady); export const b = Option.liftPredicate(value, (each) => each > 1);` },
        { name: 'allows impure conditions and non-statement Effect.when values', code: `import { Effect, Option } from 'effect'; Option.filter(value, () => count++ > 0); const result = Effect.when(use, Effect.succeed(ready)); function* run() { yield* Effect.when(open(), Effect.succeed(count++ > 1)); }` },
        { name: 'allows predicates closing over bindings declared later or non-fresh arrays', code: `import { Array, Option } from 'effect'; const defer = Option.filter(() => ready); const ready = true; defer(x); Array.filter(getCursor(), () => false);` },
    ],
    invalid: [
        {
            name: 'fixes yielded Effect.when with a lifted boolean condition',
            code: `import { Effect } from 'effect';\nfunction* f() { yield* Effect.when(fail, Effect.succeed(a > 1)); }`,
            output: `import { Effect } from 'effect';\nfunction* f() { yield* a > 1 ? fail : Effect.void; }`,
            errors: [{ messageId: 'when', line: 2 }],
        },
        { name: 'fixes piped Effect.when inside a generator statement', code: `import { Effect } from 'effect';\nfunction* f() { yield* fail.pipe(Effect.when(Effect.succeed(b))); }`, output: `import { Effect } from 'effect';\nfunction* f() { yield* b ? fail : Effect.void; }`, errors: [{ messageId: 'when', line: 2 }] },
        {
            name: 'fixes Option.liftPredicate ignoring its subject',
            code: `import { Option } from 'effect';\nconst choose = (value, ready) => Option.liftPredicate(value, () => ready);`,
            output: `import { Option } from 'effect';\nconst choose = (value, ready) => ready ? Option.some(value) : Option.none();`,
            errors: [{ messageId: 'ignored', line: 2 }],
        },
        {
            name: 'fixes piped Option.filter ignoring its subject',
            code: `import { Option } from 'effect';\nexport const select = (option, ready) => option.pipe(Option.filter(() => ready));`,
            output: `import { Option } from 'effect';\nexport const select = (option, ready) => ready ? option : Option.none();`,
            errors: [{ messageId: 'ignored', line: 2 }],
        },
        { name: 'reports Option.filter with constFalse without autofix', code: `import { constFalse, Option } from 'effect';\nOption.filter(value, constFalse);`, errors: [{ messageId: 'ignored', line: 2 }] },
    ],
});
