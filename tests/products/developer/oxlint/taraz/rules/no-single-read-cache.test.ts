import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-single-read-cache', {
    valid: [
        {
            name: 'allows returning a cached effect, reading it twice, looping over it, or capturing it in a closure',
            code: `import { Effect } from 'effect'; function* returned() { const load = yield* Effect.cached(work); return { load }; } function* twice() { const load = yield* Effect.cached(work); const first = yield* load; return [first, yield* load]; } function* looped() { const load = yield* Effect.cached(work); for (; yield* load; ) { step(); } } function* deferred() { const load = yield* Effect.cached(work); return function* task() { yield* load; }; }`,
        },
        {
            name: 'allows ScopedCache and shadowed Effect bindings',
            code: `import { Effect, ScopedCache } from 'effect'; function* scoped() { const cache = yield* ScopedCache.make(options); return yield* ScopedCache.get(cache, key); } function* shadowed(Effect) { const load = yield* Effect.cached(work); return yield* load; }`,
        },
    ],
    invalid: [
        { name: 'reports a local Effect.cached yielded once in the same generator block', code: `import { Effect } from 'effect';\nfunction* pass() { const load = yield* work.pipe(Effect.cached); return yield* load; }`, errors: [{ messageId: 'single', line: 2 }] },
        { name: 'fixes Effect.flatten(Effect.cached(work)) directly to work', code: `import { Effect } from 'effect';\nconst direct = Effect.flatten(Effect.cached(work));`, output: `const direct = work;`, errors: [{ messageId: 'single', line: 2 }] },
        { name: 'reports a local Cache.make read once via Cache.get in the same generator block', code: `import { Cache } from 'effect';\nfunction* lookup() { const cache = yield* Cache.make(options); return yield* Cache.get(cache, key); }`, errors: [{ messageId: 'single', line: 2 }] },
    ],
});
