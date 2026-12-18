import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('require-abort-signal', {
    valid: [
        {
            name: 'allows forwarding the Effect signal via Request, AbortSignal.any, alias, or helper call',
            code: `import { Effect } from 'effect'; Effect.tryPromise({ try: async (signal) => (await fetch(new Request('https://example.test', { signal }))).json(), catch: wrap }); Effect.promise((signal) => fetch('https://example.test', { signal: AbortSignal.any([external, signal]) })).pipe(Effect.timeout('2 seconds')); Effect.promise((signal) => fetch('https://example.test', configured(signal))).pipe(Effect.timeout('2 seconds')); Effect.promise((signal) => { observe(signal); const requestSignal = signal; return fetch('https://example.test', { signal: requestSignal }); }).pipe(Effect.timeout(100));`,
        },
        {
            name: 'allows fetching a prebuilt Request value, a Request subclass, or forwarding signal from an indexed tuple',
            code: `import { Effect } from 'effect'; Effect.promise(() => fetch(request)); Effect.promise(() => fetch(request, { signal: external })); class URL extends Request {} const call = (url: URL) => Effect.promise(() => fetch(url)); Effect.promise((signal) => fetch(address, { signal: [signal, external][0] })).pipe(Effect.timeout(100)); Effect.promise((signal) => fetch(new Request('https://example.test', { signal }), { signal: undefined })).pipe(Effect.timeout(100));`,
        },
        {
            name: 'allows shadowed fetch, method calls named fetch, non-signal SDK calls, and named callbacks taking AbortSignal',
            code: `import { Effect } from 'effect'; import { promises } from 'node:fs'; const make = (fetch) => Effect.promise(() => fetch('https://example.test')); Effect.promise(() => deferredContainer.fetch('https://example.test')); Effect.promise(() => watchSdk()).pipe(Effect.timeout('2 seconds')); function raw(signal: AbortSignal) { return promises.readFile(path, { signal }); } Effect.promise(raw);`,
        },
    ],
    invalid: [
        {
            name: 'suggests adding signal to fetch over new URL, URL.parse, typed URL parameter, and new Request',
            code: `import { Effect } from 'effect';\nimport { URL } from 'node:url';\nEffect.promise(() => fetch(new URL(endpoint)));\nEffect.promise(() => fetch(URL.parse(endpoint)!));\nconst request = (url: URL) => Effect.promise(() => fetch(url));\nEffect.promise(() => fetch(new Request('https://example.test')));`,
            errors: [
                {
                    messageId: 'dropped',
                    line: 3,
                    suggestions: [
                        {
                            messageId: 'dropped',
                            output: `import { Effect } from 'effect';\nimport { URL } from 'node:url';\nEffect.promise((signal) => fetch(new URL(endpoint), { signal }));\nEffect.promise(() => fetch(URL.parse(endpoint)!));\nconst request = (url: URL) => Effect.promise(() => fetch(url));\nEffect.promise(() => fetch(new Request('https://example.test')));`,
                        },
                    ],
                },
                {
                    messageId: 'dropped',
                    line: 4,
                    suggestions: [
                        {
                            messageId: 'dropped',
                            output: `import { Effect } from 'effect';\nimport { URL } from 'node:url';\nEffect.promise(() => fetch(new URL(endpoint)));\nEffect.promise((signal) => fetch(URL.parse(endpoint)!, { signal }));\nconst request = (url: URL) => Effect.promise(() => fetch(url));\nEffect.promise(() => fetch(new Request('https://example.test')));`,
                        },
                    ],
                },
                {
                    messageId: 'dropped',
                    line: 5,
                    suggestions: [
                        {
                            messageId: 'dropped',
                            output: `import { Effect } from 'effect';\nimport { URL } from 'node:url';\nEffect.promise(() => fetch(new URL(endpoint)));\nEffect.promise(() => fetch(URL.parse(endpoint)!));\nconst request = (url: URL) => Effect.promise((signal) => fetch(url, { signal }));\nEffect.promise(() => fetch(new Request('https://example.test')));`,
                        },
                    ],
                },
                {
                    messageId: 'dropped',
                    line: 6,
                    suggestions: [
                        {
                            messageId: 'dropped',
                            output: `import { Effect } from 'effect';\nimport { URL } from 'node:url';\nEffect.promise(() => fetch(new URL(endpoint)));\nEffect.promise(() => fetch(URL.parse(endpoint)!));\nconst request = (url: URL) => Effect.promise(() => fetch(url));\nEffect.promise((signal) => fetch(new Request('https://example.test'), { signal }));`,
                        },
                    ],
                },
            ],
        },
        {
            name: 'suggests adding signal to globalThis.fetch in Effect.tryPromise and scheduler.wait',
            code: `import { Effect } from 'effect';\nimport { scheduler } from 'node:timers/promises';\nEffect.tryPromise(() => globalThis.fetch('https://example.test'));\nEffect.promise(() => scheduler.wait(50));`,
            errors: [
                { messageId: 'dropped', line: 3, suggestions: [{ messageId: 'dropped', output: `import { Effect } from 'effect';\nimport { scheduler } from 'node:timers/promises';\nEffect.tryPromise((signal) => globalThis.fetch('https://example.test', { signal }));\nEffect.promise(() => scheduler.wait(50));` }] },
                { messageId: 'dropped', line: 4, suggestions: [{ messageId: 'dropped', output: `import { Effect } from 'effect';\nimport { scheduler } from 'node:timers/promises';\nEffect.tryPromise(() => globalThis.fetch('https://example.test'));\nEffect.promise((signal) => scheduler.wait(50, { signal }));` }] },
            ],
        },
        {
            name: 'reports fs.readFile with string encoding, named try callback, and signal cleared to undefined or null',
            code: `import { Effect } from 'effect';\nimport * as fs from 'node:fs/promises';\nEffect.promise(() => fs.readFile(path, 'utf-8'));\nfunction raw() { return fs.readFile(path); }\nEffect.tryPromise({ try: raw, catch: wrap });\nEffect.promise((signal) => fetch('https://example.test', { ...{ signal }, ...known, signal: undefined }));\nEffect.promise((signal) => fetch(new Request('https://example.test', { signal }), { signal: null }));`,
            errors: [
                { messageId: 'dropped', line: 3, suggestions: null },
                { messageId: 'dropped', line: 4, suggestions: null },
                { messageId: 'dropped', line: 6, suggestions: null },
                { messageId: 'dropped', line: 7, suggestions: null },
            ],
        },
        {
            name: 'suggests passing existing signal parameter under Effect.timeout and curried timeout alias',
            code: `import { Effect } from 'effect';\nEffect.timeout(Effect.promise((signal) => { observe(signal); return fetch('https://example.test'); }), '2 seconds');\nconst short = Effect.timeout(10);\nshort(Effect.promise(() => fetch('https://example.test')));`,
            errors: [
                {
                    messageId: 'timeout',
                    line: 2,
                    suggestions: [
                        { messageId: 'timeout', output: `import { Effect } from 'effect';\nEffect.timeout(Effect.promise((signal) => { observe(signal); return fetch('https://example.test', { signal }); }), '2 seconds');\nconst short = Effect.timeout(10);\nshort(Effect.promise(() => fetch('https://example.test')));` },
                    ],
                },
                {
                    messageId: 'timeout',
                    line: 4,
                    suggestions: [
                        {
                            messageId: 'timeout',
                            output: `import { Effect } from 'effect';\nEffect.timeout(Effect.promise((signal) => { observe(signal); return fetch('https://example.test'); }), '2 seconds');\nconst short = Effect.timeout(10);\nshort(Effect.promise((signal) => fetch('https://example.test', { signal })));`,
                        },
                    ],
                },
            ],
        },
        {
            name: 'reports timeout or raceFirst when fetch ignores the Effect signal in favor of external, AbortSignal.timeout, AbortController, or sequence',
            code: `import { Effect, pipe } from 'effect';\nimport { setTimeout as wait } from 'node:timers/promises';\nEffect.timeoutOption('2 seconds')(Effect.promise(() => wait(50)));\npipe(Effect.promise(() => fetch('https://example.test', { signal: external })), Effect.map(convert), Effect.timeoutOption('2 seconds'));\nEffect.promise((signal) => { observe(signal); return fetch('https://example.test', { signal: AbortSignal.timeout(5_000) }); }).pipe(Effect.timeout(100));\nEffect.promise((signal) => { observe(signal); return fetch('https://example.test', { signal: new AbortController().signal }); }).pipe(Effect.timeout(100));\nEffect.promise((signal) => fetch('https://example.test', { signal: (observe(signal), external) })).pipe(Effect.timeout(100));\nEffect.promise((signal) => fetch(endpoint, { signal: [signal, external][1] })).pipe(Effect.timeout(100));\nEffect.raceFirst(Effect.succeed('stop'), Effect.promise(() => fetch('https://example.test', { signal: external })));`,
            errors: [
                { messageId: 'timeout', line: 3, suggestions: null },
                { messageId: 'timeout', line: 4, suggestions: null },
                { messageId: 'timeout', line: 5, suggestions: null },
                { messageId: 'timeout', line: 6, suggestions: null },
                { messageId: 'timeout', line: 7, suggestions: null },
                { messageId: 'timeout', line: 8, suggestions: null },
                { messageId: 'timeout', line: 9, suggestions: null },
            ],
        },
        {
            name: 'reports defaulted or rest signal parameters because Effect inspects function arity before supplying an AbortSignal',
            code: `import { Effect } from 'effect';\nEffect.promise((signal = external) => fetch('https://example.test', { signal }));\nEffect.promise((...signals) => fetch('https://example.test', { signal: signals[0] }));\nEffect.promise((signal = fallback) => { const current = signal; const owner = current; return fetch('https://example.test', { signal: owner }); });`,
            errors: [
                { messageId: 'defaulted', line: 2 },
                { messageId: 'defaulted', line: 3 },
                { messageId: 'defaulted', line: 4 },
            ],
        },
    ],
});
