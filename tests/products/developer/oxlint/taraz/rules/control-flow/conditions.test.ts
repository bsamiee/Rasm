import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-empty-object-spread', {
    valid: [
        { name: 'allows logical AND conditional spread', code: `const out = { ...(ready && { value }) };` },
        { name: 'allows ternary spread when both branches contribute fields', code: `const out = { ...(ready ? { value } : { failed }) };` },
        { name: 'ignores ternary spread in call arguments', code: `call(...(ready ? args : {}));` },
    ],
    invalid: [
        { name: 'reports empty fallback object without autofix for non-boolean tests', code: `const out = { ...(ready ? { value } : {}) };`, errors: [{ messageId: 'empty', line: 1 }] },
        { name: 'fixes empty consequent by negating a boolean comparison', code: `const out = { ...(x === undefined ? {} : { x }) };`, output: `const out = { ...(x !== undefined && { x }) };`, errors: [{ messageId: 'empty', line: 1 }] },
    ],
});

testRule('no-lifted-condition', {
    valid: [
        { name: 'accepts a condition that is itself an effect', code: `import { Effect } from 'effect'; export const a = Effect.when(run, isReady);` },
        { name: 'accepts a predicate that reads its subject', code: `import { Option } from 'effect'; export const b = Option.liftPredicate(value, (each) => each > 1);` },
        { name: 'accepts a predicate held outside the module', code: `import { Result } from 'effect'; export const a = Result.flatMap(Result.liftPredicate(isReady, () => fallback));` },
        { name: 'accepts a predicate that destructures its subject', code: `import { Option } from 'effect'; Option.liftPredicate(value, ({ id }) => allowed);` },
        { name: 'accepts a predicate with a side effect', code: `import { Option } from 'effect'; Option.filter(value, () => count++ > 0);` },
        { name: 'ignores a Match.when predicate', code: `import { Match } from 'effect'; Match.when(() => ready, derive);` },
        { name: 'ignores a filter method of another object', code: `const choose = (config) => config.filter(() => enabled);` },
        { name: 'ignores Effect.filterOrFail', code: `import { Effect } from 'effect'; Effect.succeed(value).pipe(Effect.filterOrFail(isValid, () => invalid));` },
        { name: 'accepts a condition with a side effect', code: `import { Effect } from 'effect'; function* run() { yield* Effect.when(open(), Effect.succeed(count++ > 1)); }` },
        { name: 'accepts Effect.when held as a value', code: `import { Effect } from 'effect'; const result = Effect.when(use, Effect.succeed(ready));` },
        { name: 'accepts a deferred filter over a later constant', code: `import { Option } from 'effect'; const defer = Option.filter(() => ready); const ready = true; defer(x);` },
        { name: 'accepts a filter over a constant its function declares later', code: `import { Option } from 'effect'; function read() { return Option.filter(Option.none(), () => later); const later = true; }` },
        { name: 'ignores Array.filter over a call', code: `import { Array } from 'effect'; Array.filter(getCursor(), () => false);` },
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
