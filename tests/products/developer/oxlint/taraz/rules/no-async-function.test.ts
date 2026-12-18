import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-async-function', {
    valid: [
        { name: 'allows Effect.gen and synchronous generators', code: `import { Effect } from 'effect'; const read = () => Effect.gen(function* () { return yield* load; }); function* walk() { yield 1; }` },
        { name: 'allows an async generator registered under a configured stream event', code: `on('turn.step', {}, async function* ($, e, next) { return yield* next(e); });`, options: [{ streams: { on: ['turn.step'] } }] },
    ],
    invalid: [
        {
            name: 'reports async arrows, declarations, methods, and unconfigured async generators',
            code: `const read = async () => fetch(url);\nasync function load() { return 1; }\nclass A { async run() { return 2; } }\non('turn.step', {}, async function* ($, e, next) { return yield* next(e); });`,
            errors: [
                { messageId: 'declared', line: 1 },
                { messageId: 'declared', line: 2 },
                { messageId: 'declared', line: 3 },
                { messageId: 'declared', line: 4 },
            ],
        },
        {
            name: 'reports unlisted stream events, non-generator async callbacks, and detached async generators even when streams are configured',
            code: `on('turn.complete', async function* ($, e, next) { return yield* next(e); });\non('turn.step', {}, async ($, e, next) => next(e));\nconst stream = async function* () { yield 1; };`,
            options: [{ streams: { on: ['turn.step'] } }],
            errors: [
                { messageId: 'declared', line: 1 },
                { messageId: 'declared', line: 2 },
                { messageId: 'declared', line: 3 },
            ],
        },
    ],
});
