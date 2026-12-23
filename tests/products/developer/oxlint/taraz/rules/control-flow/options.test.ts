import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-guarded-unwrap', {
    valid: [
        { name: 'ignores an arm whose callback shadows the subject', code: `import { Option } from 'effect'; const read = (x) => Option.isSome(x) ? list.map((x) => x.value) : [];` },
        { name: 'ignores a subject called twice', code: `import { Option } from 'effect'; const read = () => Option.isSome(next()) ? next().value : null;` },
        { name: 'ignores an arm that reads the value where the guard fails', code: `import { Option } from 'effect'; const read = (x) => Option.isSome(x) ? true : x.value;` },
        { name: 'ignores an arm that yields the value', code: `import { Option } from 'effect'; function* read(x) { return Option.isSome(x) ? yield* inspect(x.value) : 0; }` },
        { name: 'ignores an arm that reads the whole subject', code: `import { Option } from 'effect'; const read = (x) => Option.isSome(x) ? inspect(x, x.value) : x;` },
        { name: 'ignores a subject reassigned after the guard', code: `import { Option } from 'effect'; let value = Option.some(1); const read = Option.isSome(value) ? () => value.value : () => 0; value = Option.some(2);` },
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
        { name: 'fixes a negated Result.isSuccess with a null fallback', code: `import { Result } from 'effect';\nconst read = (x) => !Result.isSuccess(x) ? null : x.success;`, output: `import { Result } from 'effect';\nconst read = (x) => Result.getOrNull(x);`, errors: [{ messageId: 'direct', line: 2 }] },
    ],
});

testRule('no-restated-match', {
    valid: [
        { name: 'accepts a match whose present arm reads a property', code: `import { Option } from 'effect'; Option.match(value, { onNone: () => false, onSome: (held) => held.ready });` },
        { name: 'accepts a match whose present arm ignores its value', code: `import { Option } from 'effect'; Option.match(value, { onNone: () => fallback, onSome: (held) => other });` },
    ],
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
        {
            name: 'fixes a piped Option.match returning Option.none to Option.flatMap',
            code: `import { Option, pipe } from 'effect';\nconst held = pipe(value, Option.match({ onNone: () => Option.none(), onSome: find }));`,
            output: `import { Option } from 'effect';\nconst held = Option.flatMap(value, find);`,
            errors: [{ messageId: 'restated', line: 2 }],
        },
    ],
});

testRule('prefer-undefined-or', {
    valid: [
        { name: 'accepts a fallback other than null or undefined', code: `import { Option } from 'effect'; Option.fromNullishOr(value ?? fallback);` },
        { name: 'accepts a null fallback in fromUndefinedOr', code: `import { Option } from 'effect'; Option.fromUndefinedOr(value ?? null);` },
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
        { name: 'reports a match whose cases are held outside the call', code: `import { Option } from 'effect';\nconst a = Option.match(Option.fromUndefinedOr(x), cases);`, errors: [{ messageId: 'wrapped', line: 2 }] },
        { name: 'fixes the round trip of a nullable value', code: `import { Option } from 'effect';\nconst a = Option.getOrNull(Option.fromNullOr(open()));`, output: `const a = open();`, errors: [{ messageId: 'direct', line: 2 }] },
        { name: 'fixes Option.isNone over fromUndefinedOr to a comparison', code: `import { Option } from 'effect';\nconst a = Option.isNone(Option.fromUndefinedOr(value));`, output: `const a = value === undefined;`, errors: [{ messageId: 'presence', line: 2 }] },
        { name: 'fixes Option.isSome over fromNullOr to a comparison', code: `import { Option } from 'effect';\nconst a = Option.isSome(Option.fromNullOr(value));`, output: `const a = value !== null;`, errors: [{ messageId: 'presence', line: 2 }] },
        { name: 'fixes a lazy fallback over fromNullishOr to nullish coalescing', code: `import { Option } from 'effect';\nconst a = Option.getOrElse(Option.fromNullishOr(open()), () => fallback);`, output: `const a = open() ?? fallback;`, errors: [{ messageId: 'fallback', line: 2 }] },
        { name: 'fixes a lazy fallback over fromNullOr to a ternary', code: `import { Option } from 'effect';\nconst a = Option.getOrElse(Option.fromNullOr(value), () => fallback);`, output: `const a = value === null ? fallback : value;`, errors: [{ messageId: 'fallback', line: 2 }] },
    ],
});
