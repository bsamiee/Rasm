import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-projection-generator', {
    valid: [
        {
            name: 'allows Effect.gen yielding an inline call or an unknown Yieldable value',
            code: `import { Effect } from 'effect'; Effect.gen(function* () { const row = yield* open(); return row.count; }); const held = makeYieldable(); Effect.gen(function* () { const row = yield* held; return row.count; }); function project(input: Yieldable<Row>) { return Effect.gen(function* () { const row = yield* input; return row.count; }); }`,
        },
        { name: 'allows Effect.gen returning a single yield* directly or chaining a second yield*', code: `import { Effect } from 'effect'; const open = Effect.sync(load); Effect.gen(function* () { return yield* open; }); Effect.gen(function* () { const row = yield* open; return yield* validate(row); });` },
        {
            name: 'allows Effect.gen whose return reads arguments or suspends this',
            code: `import { Effect } from 'effect'; const open = Effect.sync(load); Effect.gen(function* () { const row = yield* open; return [row, arguments]; }); Effect.gen(function* () { const row = yield* open; return () => ({ row, own: this }); });`,
        },
        {
            name: 'allows Effect.gen referencing an Effect declared later or reassigned after capture',
            code: `import { Effect } from 'effect'; const operation = Effect.gen(function* () { const row = yield* open; return row.count; }); const open = Effect.sync(load); function project(input: Effect.Effect<Row>) { const plan = Effect.gen(function* () { const row = yield* input; return row.count; }); input = replacement; return plan; }`,
        },
        {
            name: 'allows Effect.gen in a parameter default before the Effect parameter or with shadowed Effect',
            code: `import { Effect } from 'effect'; function project(plan = Effect.gen(function* () { const row = yield* open; return row.count; }), open: Effect.Effect<Row>) { return plan; } const built = Effect.sync(load); use((Effect) => Effect.gen(function* () { const row = yield* built; return row.count; }));`,
        },
    ],
    invalid: [
        {
            name: 'fixes single-yield projection generator over a local Effect to Effect.map',
            code: `import { Effect } from 'effect';\nconst open = Effect.sync(load);\nEffect.gen(function* () { const row = yield* open; return row.count; });`,
            output: `import { Effect } from 'effect';\nconst open = Effect.sync(load);\nEffect.map(open, (row) => row.count);`,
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
