import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-discarded-branch', {
    valid: [
        {
            name: 'allows match and map calls with side-effecting callbacks or used return values',
            code: `import { Array, Function, Option } from 'effect'; run(test ? act : Function.constVoid); const a = Option.map(x, act); Option.match(x, { onNone: () => skip(), onSome: act }); const run = () => Option.match(x, { onNone: () => undefined, onSome: read }); Array.match(xs, { onEmpty: () => 0, onNonEmpty: sum });`,
        },
        { name: 'allows match returning constVoid when its return value is consumed', code: `import { Function, Option } from 'effect'; const result = Option.match(x, { onNone: Function.constVoid, onSome: length }); consume(result);` },
        { name: 'allows Array.match with spread handlers whose arms cannot be proved pure', code: `import { Array, Function } from 'effect'; Array.match(items, { onEmpty: Function.constVoid, ...handlers });` },
        { name: 'allows tap, map, and UndefinedOr.match with side-effecting callbacks', code: `import { Function, Option, UndefinedOr } from 'effect'; Option.tap(value, act); Option.map(value, act); UndefinedOr.match(value, { onUndefined: Function.constVoid, onDefined: act });` },
        { name: 'allows Array.map building effects passed to Effect.all', code: `import { Array, Effect } from 'effect'; const tasks = Array.map(inputs, (id) => Effect.sync(() => write(id))); Effect.all(tasks);` },
        { name: 'allows yielding an Effect returned by Option.match', code: `import { Effect, Option } from 'effect'; function* run() { yield* Option.match(x, { onNone: () => Effect.void, onSome: Effect.succeed }); }` },
        { name: 'allows callbacks that execute their Effect via runSync', code: `import { Effect, Option } from 'effect'; Option.tap(x, (n) => Effect.sync(() => write(n)).pipe(Effect.runSync)); [1, 2].forEach((id) => { Effect.runSync(Effect.sync(() => write(id))); });` },
        { name: 'allows async forEach callbacks and callbacks that only pass a thunk to a recorder', code: `import { Effect } from 'effect'; [1, 2].forEach(async (id) => { await write(id); }); [1, 2].forEach((id) => { const prepare = () => Effect.sync(() => write(id)); record(prepare); });` },
    ],
    invalid: [
        { name: 'reports discarded Option.map with Function.identity', code: `import { Function, Option } from 'effect';\nOption.map(x, Function.identity);`, errors: [{ messageId: 'value', line: 2 }] },
        { name: 'reports discarded Array.match with pure arms', code: `import { Array, Function } from 'effect';\nArray.match(xs, { onEmpty: () => false, onNonEmpty: Function.identity });`, errors: [{ messageId: 'value', line: 2 }] },
        { name: 'reports pure Option.map discarded via void sequence and satisfies', code: `import { Function, Option } from 'effect';\nvoid (audit(), Option.map(value, Function.identity) satisfies Option.Option<number>);`, errors: [{ messageId: 'value', line: 2 }] },
        { name: 'reports piped Option.tap discarding Effect.log', code: `import { Effect, Option } from 'effect';\nx.pipe(Option.filter(test), Option.tap(Effect.log));`, errors: [{ messageId: 'effect', line: 2 }] },
        { name: 'reports discarded Option.match whose onSome arm builds a lazy Effect', code: `import { Effect, Option } from 'effect';\nOption.match(x, { onNone: () => undefined, onSome: () => Effect.sync(act) });`, errors: [{ messageId: 'effect', line: 2 }] },
        { name: 'reports Result.tap discarding a lazy Effect even when the Result is kept', code: `import { Effect, Result } from 'effect';\nconst held = Result.tap(x, Effect.succeed);`, errors: [{ messageId: 'effect', line: 2 }] },
        { name: 'reports conditional Effect returned from Option.tap', code: `import { Effect, Option } from 'effect';\nOption.tap(x, (n) => n > 0 ? Effect.sync(() => write(n)).pipe(Effect.asVoid) : Effect.void);`, errors: [{ messageId: 'effect', line: 2 }] },
        { name: 'reports curried Array.forEach discarding Effect.log', code: `import { Array, Effect } from 'effect';\nArray.forEach(Effect.log)(rows);`, errors: [{ messageId: 'effect', line: 2 }] },
        { name: 'reports native forEach returning suspended Effect.never', code: `import { Effect } from 'effect';\n[1, 2].forEach(() => Effect.never);`, errors: [{ messageId: 'effect', line: 2 }] },
        { name: 'reports native forEach returning a composed Effect.map', code: `import { Effect } from 'effect';\n[1, 2].forEach((id) => Effect.map(store(id), project));`, errors: [{ messageId: 'effect', line: 2 }] },
        { name: 'reports native forEach referencing a local function that returns an Effect', code: `import { Effect } from 'effect';\nfunction write(id: number) { return Effect.sync(() => store(id)); }\n[1, 2].forEach(write);\nwatch(write);`, errors: [{ messageId: 'effect', line: 3 }] },
        { name: 'reports native forEach block with a conditional return of a lazy Effect', code: `import { Effect } from 'effect';\n[1, 2].forEach((id) => { if (id === 2) return Effect.sync(() => store(id)); });`, errors: [{ messageId: 'effect', line: 2 }] },
    ],
});
