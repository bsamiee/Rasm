import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-eager-acquire', {
    valid: [
        {
            name: 'allows lazy acquisition through Effect.sync or Effect.promise',
            code: `import { Effect } from 'effect'; import { open } from 'node:fs/promises'; const socket = Effect.sync(() => new WebSocket(endpoint)); Effect.acquireUseRelease(Effect.sync(() => new Session()), use, close); Effect.acquireDisposable(Effect.promise(() => open(path)));`,
        },
        {
            name: 'allows wrapping pre-existing host objects, non-resource URLs, or shadowed constructors',
            code: `import { Effect } from 'effect'; const capture = (host) => Effect.acquireRelease(Effect.succeed(host), detach); Effect.acquireRelease(Effect.succeed(host.client), detach); Effect.acquireRelease(Effect.succeed(shared.lookup()), release); Effect.acquireRelease(Effect.succeed(new URL(address)), record); function x(WebSocket) { return Effect.succeed(new WebSocket(arg)); } const scope = (Worker) => Effect.acquireRelease(Effect.succeed(new Worker(metadata)), detach); const connect = (Effect) => Effect.acquireRelease(Effect.succeed(new Session()), close);`,
        },
    ],
    invalid: [
        { name: 'reports standalone Effect.succeed wrapping a freshly constructed host resource', code: `import { Effect } from 'effect';\nEffect.succeed(new WebSocket(endpoint));`, errors: [{ messageId: 'escape', line: 2 }] },
        {
            name: 'suggests wrapping an inline resource inside acquireRelease with Effect.sync',
            code: `import { Effect } from 'effect';\nEffect.acquireRelease(Effect.succeed(new Worker(url)), terminate);`,
            errors: [{ messageId: 'eager', line: 2, suggestions: [{ messageId: 'eager', output: `import { Effect } from 'effect';\nEffect.acquireRelease(Effect.sync(() => new Worker(url)), terminate);` }] }],
        },
        {
            name: 'suggests rewriting standalone succeed from effect/Effect wrapping node:fs openSync',
            code: `import { acquireRelease, succeed } from 'effect/Effect';\nimport { openSync as fd } from 'node:fs';\nconst alreadyOpen = succeed(fd(path, 'r'));\nacquireRelease(alreadyOpen, close);`,
            errors: [
                {
                    messageId: 'eager',
                    line: 3,
                    suggestions: [{ messageId: 'eager', output: `import * as Effect from 'effect/Effect';\nimport { acquireRelease } from 'effect/Effect';\nimport { openSync as fd } from 'node:fs';\nconst alreadyOpen = Effect.sync(() => fd(path, 'r'));\nacquireRelease(alreadyOpen, close);` }],
                },
            ],
        },
        {
            name: 'reports returning an already-constructed Worker, aliased worker_threads Thread, or eager fs promise inside acquisition',
            code: `import { Effect } from 'effect';\nimport { open } from 'node:fs/promises';\nimport { Worker as Thread } from 'node:worker_threads';\nconst worker = new Worker(url);\nEffect.acquireUseRelease(Effect.sync(() => worker), dispatch, terminate);\nconst started = new Thread(file);\nconst held = started;\nconst acquire = Effect.succeed(held);\nconst initial = acquire;\nEffect.acquireRelease(initial, terminate);\nconst opening = open(path);\nEffect.acquireDisposable(Effect.tryPromise({ try: () => opening, catch: wrap }));`,
            errors: [
                { messageId: 'eager', line: 5, suggestions: null },
                { messageId: 'eager', line: 8, suggestions: null },
                { messageId: 'eager', line: 12, suggestions: null },
            ],
        },
    ],
});
