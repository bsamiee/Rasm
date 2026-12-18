import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('prefer-undefined-or', {
    valid: [
        { name: 'allows non-nullish fallback in fromNullishOr and null fallback in fromUndefinedOr', code: `import { Option } from 'effect'; Option.fromNullishOr(value ?? fallback); Option.fromUndefinedOr(value ?? null);` },
        { name: 'allows coalescing against a shadowed undefined binding', code: `import { Option } from 'effect'; function f(undefined) { return Option.fromNullishOr(x ?? undefined); }` },
        { name: 'allows an Option pipeline with intermediate combinators', code: `import { Option } from 'effect'; export const a = Option.fromUndefinedOr(x).pipe(Option.filter(test), Option.match({ onNone, onSome }));` },
        { name: 'allows Option.match over fromNullishOr where null and undefined both mean absence', code: `import { Option } from 'effect'; const a = Option.match(Option.fromNullishOr(value), { onNone, onSome });` },
        { name: 'allows mapping fromNullishOr before getOrUndefined', code: `import { Option } from 'effect'; const a = Option.fromNullishOr(value).pipe(Option.map(project), Option.getOrUndefined);` },
    ],
    invalid: [
        { name: 'fixes redundant null coalesce inside Option.fromNullishOr', code: `import { Option } from 'effect';\nOption.fromNullishOr(value ?? null);`, output: `import { Option } from 'effect';\nOption.fromNullishOr(value);`, errors: [{ messageId: 'coalesce', line: 2 }] },
        { name: 'fixes redundant undefined coalesce piped into Option.fromNullishOr', code: `import { Option, pipe } from 'effect';\npipe(input ?? undefined, Option.fromNullishOr);`, output: `import { Option } from 'effect';\nOption.fromNullishOr(input);`, errors: [{ messageId: 'coalesce', line: 2 }] },
        {
            name: 'fixes single-match Option.fromUndefinedOr to UndefinedOr.match',
            code: `import { Option } from 'effect';\nconst a = Option.match(Option.fromUndefinedOr(x), { onNone, onSome });`,
            output: `import { UndefinedOr } from 'effect';\nconst a = UndefinedOr.match(x, { onUndefined: onNone, onDefined: onSome });`,
            errors: [{ messageId: 'wrapped', line: 2 }],
        },
        { name: 'fixes identity round trip through Option.fromUndefinedOr and getOrUndefined', code: `import { Option } from 'effect';\nconst a = Option.getOrUndefined(Option.fromUndefinedOr(open()));`, output: `const a = open();`, errors: [{ messageId: 'direct', line: 2 }] },
        { name: 'fixes piped fromNullishOr and getOrUndefined to nullish coalescing', code: `import { Option, pipe } from 'effect';\nconst a = pipe(value, Option.fromNullishOr, Option.getOrUndefined);`, output: `const a = value ?? undefined;`, errors: [{ messageId: 'nullish', line: 2 }] },
        { name: 'fixes fromUndefinedOr and getOrNull to nullish coalescing', code: `import { Option } from 'effect';\nconst a = Option.getOrNull(Option.fromUndefinedOr(open()));`, output: `const a = open() ?? null;`, errors: [{ messageId: 'nullish', line: 2 }] },
        {
            name: 'fixes single map over fromUndefinedOr to UndefinedOr.map',
            code: `import { Option } from 'effect';\nconst a = Option.fromUndefinedOr(value).pipe(Option.map(project), Option.getOrUndefined);`,
            output: `import { UndefinedOr } from 'effect';\nconst a = UndefinedOr.map(value, project);`,
            errors: [{ messageId: 'mapped', line: 2 }],
        },
        { name: 'fixes getOrElse over fromUndefinedOr of an identifier to a lazy ternary', code: `import { Option } from 'effect';\nconst a = Option.getOrElse(Option.fromUndefinedOr(value), onNone);`, output: `const a = value === undefined ? onNone() : value;`, errors: [{ messageId: 'fallback', line: 2 }] },
        { name: 'reports getOrElse over fromUndefinedOr of a call without duplicating evaluation', code: `import { Option } from 'effect';\nconst a = Option.getOrElse(Option.fromUndefinedOr(open()), onNone);`, errors: [{ messageId: 'fallback', line: 2 }] },
        { name: 'fixes Option.isSome over fromNullishOr to Predicate.isNotNullish', code: `import { Option } from 'effect';\nconst a = Option.isSome(Option.fromNullishOr(value));`, output: `import { Predicate } from 'effect';\nconst a = Predicate.isNotNullish(value);`, errors: [{ messageId: 'presence', line: 2 }] },
    ],
});
