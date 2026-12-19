import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-projection-generator', {
    valid: [
        { name: 'accepts a generator over an unknown yieldable value', code: `import { Effect } from 'effect'; const open = makeYieldable(); Effect.gen(function* () { const row = yield* open; return row.count; });` },
        { name: 'accepts a generator over a parameter of another type', code: `import { Effect } from 'effect'; function project(open: Yieldable<Row>) { return Effect.gen(function* () { const row = yield* open; return row.count; }); }` },
        { name: 'accepts a generator that yields its only effect in the return', code: `import { Effect } from 'effect'; const open = Effect.sync(load); Effect.gen(function* () { return yield* open; });` },
        { name: 'accepts a generator that yields a second effect', code: `import { Effect } from 'effect'; const open = Effect.sync(load); Effect.gen(function* () { const row = yield* open; return yield* validate(row); });` },
        { name: 'accepts a generator whose result reads arguments', code: `import { Effect } from 'effect'; const open = Effect.sync(load); Effect.gen(function* () { const row = yield* open; return [row, arguments]; });` },
        { name: 'accepts a generator whose result suspends this', code: `import { Effect } from 'effect'; const open = Effect.sync(load); Effect.gen(function* () { const row = yield* open; return () => ({ row, own: this }); });` },
        { name: 'accepts a generator over an effect declared later', code: `import { Effect } from 'effect'; const operation = Effect.gen(function* () { const row = yield* open; return row.count; }); const open = Effect.sync(load);` },
        { name: 'accepts a generator over a reassigned parameter', code: `import { Effect } from 'effect'; function project(open: Effect.Effect<Row>) { const plan = Effect.gen(function* () { const row = yield* open; return row.count; }); open = replacement; return plan; }` },
        { name: 'accepts a generator in a default before its parameter', code: `import { Effect } from 'effect'; function project(plan = Effect.gen(function* () { const row = yield* open; return row.count; }), open: Effect.Effect<Row>) { return plan; }` },
        { name: 'ignores a shadowed Effect', code: `import { Effect } from 'effect'; const open = Effect.sync(load); use((Effect) => Effect.gen(function* () { const row = yield* open; return row.count; }));` },
    ],
    invalid: [
        {
            name: 'maps a held Effect while preserving deferred construction inside another generator',
            code: `import { Effect } from 'effect';\nconst open = Effect.sync(load);\nEffect.gen(function* () { const row = yield* open; return row.count; });\nEffect.gen(function* () { const row = yield* Effect.sync(load); return row.count; });`,
            output: `import { Effect } from 'effect';\nconst open = Effect.sync(load);\nEffect.map(open, (row) => row.count);\nEffect.gen(function* () { const row = yield* Effect.sync(load); return row.count; });`,
            errors: [{ messageId: 'project', line: 3 }],
        },
        {
            name: 'fixes destructuring projection generator returning an object literal and updates effect/Effect imports',
            code: `import { gen, sync } from 'effect/Effect';\nconst open = sync(load);\nuse(gen(function* () { const { count } = yield* open; return { count }; }));`,
            output: `import * as Effect from 'effect/Effect';\nimport { sync } from 'effect/Effect';\nconst open = sync(load);\nuse(Effect.map(open, ({ count }) => ({ count })));`,
            errors: [{ messageId: 'project', line: 3 }],
        },
        {
            name: 'fixes identity projection generator directly to the yielded Effect',
            code: `import * as FX from 'effect/Effect';\nfunction project() { const open = FX.sync(load);\nreturn FX.gen(function* () { const row = yield* open; return row; }); }`,
            output: `import * as FX from 'effect/Effect';\nfunction project() { const open = FX.sync(load);\nreturn open; }`,
            errors: [{ messageId: 'identity', line: 3 }],
        },
        {
            name: 'fixes single-yield projection generator over an Effect-typed parameter',
            code: `import { Effect } from 'effect';\nfunction project(open: Effect.Effect<Row>) { return Effect.gen(function* () { const row = yield* open; return row.count; }); }`,
            output: `import { Effect } from 'effect';\nfunction project(open: Effect.Effect<Row>) { return Effect.map(open, (row) => row.count); }`,
            errors: [{ messageId: 'project', line: 2 }],
        },
    ],
});

testRule('no-untraced-trailing-step', {
    valid: [
        { name: 'accepts a trailing Effect step', code: `import { Effect } from 'effect'; Effect.fn('a')(function* () {}, Effect.scoped);` },
        { name: 'accepts a trailing stream run', code: `import { Effect, Stream } from 'effect'; Effect.fn('drain')(function* () { return stream; }, Stream.unwrap, Stream.runDrain);` },
        { name: 'accepts a trailing layer launch', code: `import { Effect, Layer } from 'effect'; Effect.fn('launch')(function* () { return layer; }, Layer.unwrap, Layer.launch);` },
        { name: 'allows unnamed Effect.fn ending in Stream.unwrap because no span is attached', code: `import { Effect, Stream } from 'effect'; Effect.fn(function* () { return stream; }, Stream.unwrap);` },
    ],
    invalid: [
        { name: 'reports Stream.unwrap as the trailing step of a named Effect.fn', code: `import { Effect, Stream } from 'effect';\nEffect.fn('a')(function* () {}, Stream.unwrap);`, errors: [{ messageId: 'untraced', line: 2 }] },
        { name: 'reports Layer.unwrap as the trailing step of a named Effect.fn', code: `import { Effect, Layer } from 'effect';\nEffect.fn('a')(function* () { return layer; }, Layer.unwrap);`, errors: [{ messageId: 'untraced', line: 2 }] },
    ],
});
