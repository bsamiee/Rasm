import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-guarded-unwrap', {
    valid: [
        { name: 'allows guards whose arm does not unwrap the same fixed subject', code: `import { Option } from 'effect'; const a = (x) => Option.isSome(x) ? list.map((x) => x.value) : []; const b = () => Option.isSome(next()) ? next().value : null;` },
        {
            name: 'allows arms that yield, read the whole wrapper, or capture mutable let bindings',
            code: `import { Option } from 'effect'; function* a(x) { return Option.isSome(x) ? yield* inspect(x.value) : 0; } const b = (x) => Option.isSome(x) ? inspect(x, x.value) : x; let value = Option.some(1); const c = Option.isSome(value) ? () => value.value : () => 0; value = Option.some(2);`,
        },
        { name: 'ignores non-Effect Result guards', code: `import { Result } from 'other'; const read = (x) => Result.isSuccess(x) ? x.success : null;` },
    ],
    invalid: [
        {
            name: 'fixes Option.isNone ternary to Option.match',
            code: `import { Option } from 'effect';\nconst read = (x) => Option.isNone(x) ? fallback : x.value.name;`,
            output: `import { Option } from 'effect';\nconst read = (x) => Option.match(x, { onNone: () => fallback, onSome: (value) => value.name });`,
            errors: [{ messageId: 'unwrapped', line: 2 }],
        },
        {
            name: 'fixes negated Result.isFailure ternary to Result.match',
            code: `import { Result } from 'effect';\nconst read = (x) => !Result.isFailure(x) ? fallback : x.failure;`,
            output: `import { Result } from 'effect';\nconst read = (x) => Result.match(x, { onFailure: (failure) => failure, onSuccess: () => fallback });`,
            errors: [{ messageId: 'unwrapped', line: 2 }],
        },
        {
            name: 'fixes named effect/Exit guard import into Exit.match',
            code: `import { isSuccess } from 'effect/Exit';\nconst read = (x) => isSuccess(x) ? f(x.value) : fallback;`,
            output: `import * as Exit from 'effect/Exit';\nconst read = (x) => Exit.match(x, { onFailure: () => fallback, onSuccess: (value) => f(value) });`,
            errors: [{ messageId: 'unwrapped', line: 2 }],
        },
        { name: 'fixes Option undefined fallback to Option.getOrUndefined', code: `import { Option } from 'effect';\nconst read = (x) => Option.isSome(x) ? x.value : undefined;`, output: `import { Option } from 'effect';\nconst read = (x) => Option.getOrUndefined(x);`, errors: [{ messageId: 'direct', line: 2 }] },
        { name: 'fixes Result null fallback to Result.getOrNull', code: `import { Result } from 'effect';\nconst read = (x) => Result.isFailure(x) ? null : x.success;`, output: `import { Result } from 'effect';\nconst read = (x) => Result.getOrNull(x);`, errors: [{ messageId: 'direct', line: 2 }] },
        {
            name: 'uses Exit.match instead of getOrUndefined for Exit undefined fallback',
            code: `import { Exit } from 'effect';\nconst read = (x) => Exit.isFailure(x) ? undefined : x.value;`,
            output: `import { Exit } from 'effect';\nconst read = (x) => Exit.match(x, { onFailure: () => undefined, onSuccess: (value) => value });`,
            errors: [{ messageId: 'unwrapped', line: 2 }],
        },
    ],
});
