import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-restated-match', {
    valid: [{ name: 'allows matches where onSome is not a boolean predicate or transforms the value', code: `import { Option } from 'effect'; Option.match(value, { onNone: () => false, onSome: (held) => held.ready }); Option.match(value, { onNone: () => fallback, onSome: (held) => other });` }],
    invalid: [
        {
            name: 'fixes Option.match returning false on none to Option.exists',
            code: `import { Function, Option } from 'effect';\nconst held = Option.match(value, { onNone: Function.constFalse, onSome: (held) => held > 1 });`,
            output: `import { Option } from 'effect';\nconst held = Option.exists(value, (held) => held > 1);`,
            errors: [{ messageId: 'restated', line: 2 }],
        },
        {
            name: 'fixes piped Option.match returning false on none inside a pipe chain',
            code: `import { Option } from 'effect';\nconst held = value.pipe(Option.filter(keep), Option.match({ onSome: (held) => !held, onNone: () => false }));`,
            output: `import { Option } from 'effect';\nconst held = value.pipe(Option.filter(keep), Option.exists((held) => !held));`,
            errors: [{ messageId: 'restated', line: 2 }],
        },
        {
            name: 'fixes Option.match returning Option.none on none to Option.flatMap',
            code: `import { Option } from 'effect';\nconst held = Option.match(value, { onNone: Option.none, onSome: find });`,
            output: `import { Option } from 'effect';\nconst held = Option.flatMap(value, find);`,
            errors: [{ messageId: 'restated', line: 2 }],
        },
        {
            name: 'fixes Option.match returning identity on some to Option.getOrElse',
            code: `import { Option } from 'effect';\nconst held = Option.match(value, { onSome: (held) => held, onNone: () => 0 });`,
            output: `import { Option } from 'effect';\nconst held = Option.getOrElse(value, () => 0);`,
            errors: [{ messageId: 'restated', line: 2 }],
        },
        {
            name: 'fixes Result.match returning Function.identity on success to Result.getOrElse',
            code: `import { Function, Result } from 'effect';\nconst held = Result.match(value, { onFailure: recover, onSuccess: Function.identity });`,
            output: `import { Result } from 'effect';\nconst held = Result.getOrElse(value, recover);`,
            errors: [{ messageId: 'restated', line: 2 }],
        },
    ],
});
