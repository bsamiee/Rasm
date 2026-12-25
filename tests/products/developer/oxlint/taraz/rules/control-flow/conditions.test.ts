import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-coalesced-branch', {
    valid: [
        { name: 'accepts one branch whose value can itself be absent', code: `const url = (isCurrent ? release.sourceUrl : undefined) ?? fallback;` },
        { name: 'accepts optional values mapped before a fallback', code: `const tag = (code === undefined ? undefined : byCode.get(code)) ?? (status === undefined ? undefined : byStatus.get(status)) ?? 'unknown';` },
        { name: 'accepts a choice between two present values', code: `const label = (isOpen ? open : shut) ?? (isWide ? wide : narrow);` },
    ],
    invalid: [
        { name: 'reports a choice by kind written as coalesced ternaries', code: `const size = (node.type === 'file' ? node.bytes : undefined) ?? (node.type === 'folder' ? node.count : undefined);`, errors: [{ messageId: 'joined', line: 1 }] },
        { name: 'reports a chain once at its whole expression', code: `const name = (isA ? a : undefined) ?? (isB ? null : b) ?? (isC ? c : undefined) ?? d;`, errors: [{ messageId: 'joined', line: 1 }] },
    ],
});

testRule('no-empty-object-spread', {
    valid: [
        { name: 'allows logical AND conditional spread', code: `const out = { ...(ready && { value }) };` },
        { name: 'allows ternary spread when both branches contribute fields', code: `const out = { ...(ready ? { value } : { failed }) };` },
        { name: 'ignores ternary spread in call arguments', code: `call(...(ready ? args : {}));` },
    ],
    invalid: [
        { name: 'reports empty fallback object without autofix for non-boolean tests', code: `const out = { ...(ready ? { value } : {}) };`, errors: [{ messageId: 'empty', line: 1 }] },
        { name: 'reports an empty consequent under another test without a fix', code: `const out = { ...(isEmpty(x) ? {} : { x }) };`, errors: [{ messageId: 'empty', line: 1 }] },
        ...[
            ['x !== y', 'x === y'],
            ['a < b', '!(a < b)'],
            [`'k' in o`, `!('k' in o)`],
            ['x instanceof Y', '!(x instanceof Y)'],
            ['!x', '!!x'],
            ['!(a < b)', 'a < b'],
            ['a < b && c < d', '!(a < b && c < d)'],
            ['a !== b && c !== d', '(a === b || c === d)'],
            ['a !== b || !c', '(a === b && !!c)'],
        ].map(([test, inverse]) => ({ name: `fixes an empty consequent under ${test}`, code: `const out = { ...(${test} ? {} : { x }) };`, output: `const out = { ...(${inverse?.replace(/^\((?<inner>a === b && .*)\)$/v, '$<inner>')} && { x }) };`, errors: [{ messageId: 'empty' as const, line: 1 }] })),
        { name: 'fixes empty consequent by negating a boolean comparison', code: `const out = { ...(x === undefined ? {} : { x }) };`, output: `const out = { ...(x !== undefined && { x }) };`, errors: [{ messageId: 'empty', line: 1 }] },
    ],
});

testRule('no-negated-group', {
    valid: [
        ...['!(a && b)', '!(a || b)', '!(a || b || !c)', '!(a < b && c >= d)', '!(a ?? !b)', '!!(!a || !b)', '!(a === b || c === d)'].map((test) => ({ name: `accepts ${test}`, code: `if (${test}) {}` })),
        { name: 'accepts a value whose operand would lose its boolean', code: `const isIdle = !(!task || isBlocked);` },
    ],
    invalid: [
        ...[
            ['!(!a && !b)', 'a || b'],
            ['!(!a || b)', 'a && !b'],
            ['!(a !== b && c)', 'a === b || !c'],
            ['!(!a || b < c)', 'a && !(b < c)'],
            ['!(!a || (b && c))', 'a && !(b && c)'],
            ['!((!a && !b) || c)', '(a || b) && !c'],
            ['!(a || !b || c || d !== e)', '!a && b && !c && d === e'],
            ['!(!a || !(b || c)) && d', 'a && (b || c) && d'],
            ['!(!a && b) && c', '(a || !b) && c'],
        ].map(([test, inverse]) => ({ name: `fixes ${test}`, code: `if (${test}) {}`, output: `if (${inverse}) {}`, errors: [{ messageId: 'negated' as const, line: 1 }] })),
        { name: 'fixes a value whose parts are all boolean', code: `const canPan = isPrimary && !(target !== undefined && target.closest(except) !== null);`, output: `const canPan = isPrimary && (target === undefined || target.closest(except) === null);`, errors: [{ messageId: 'negated', line: 1 }] },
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
        { name: 'reports a predicate of Option.liftPredicate that tests something else', code: `import { Option } from 'effect';\nconst step = (path) => Option.liftPredicate([path, parent(path)], () => path !== root);`, errors: [{ messageId: 'ignored', line: 2 }] },
        { name: 'reports Option.filter with constFalse without autofix', code: `import { constFalse, Option } from 'effect';\nOption.filter(value, constFalse);`, errors: [{ messageId: 'ignored', line: 2 }] },
    ],
});
