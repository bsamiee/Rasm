import { ok } from 'node:assert/strict';
import { devNull } from 'node:os';
import { PassThrough } from 'node:stream';
import { Predicate } from 'effect';
import { expect, it } from 'vitest';
import { testRule } from '#/test-rule';

// --- [OPERATIONS] ----------------------------------------------------------------------

const member = async (source: string, name: string): Promise<unknown> => {
    const operations: unknown = await import(source);
    return Predicate.hasProperty(operations, name) ? operations[name] : undefined;
};

// --- [FIXTURES] ------------------------------------------------------------------------

const SIGNALLED = [
    { source: 'node:events', name: 'once', text: `emitter, 'ready'`, given: () => [new EventTarget(), 'ready'] },
    { source: 'node:fs/promises', name: 'readFile', text: 'path', given: () => [import.meta.filename] },
    { source: 'node:fs/promises', name: 'writeFile', text: 'path, text', given: () => [devNull, ''] },
    { source: 'node:stream/promises', name: 'finished', text: 'stream', given: () => [new PassThrough()] },
    { source: 'node:timers/promises', name: 'setImmediate', text: 'value', given: () => [undefined] },
    { source: 'node:timers/promises', name: 'setTimeout', text: '10, value', given: () => [10, undefined] },
];

// --- [TESTS] ---------------------------------------------------------------------------

it.for(SIGNALLED)('$name of $source stops at the signal the rule asks for', async ({ source, name, given }) => {
    const operation = await member(source, name);
    ok(Predicate.isFunction(operation));

    await expect(Reflect.apply(operation, undefined, [...given(), { signal: AbortSignal.abort() }])).rejects.toMatchObject({ name: 'AbortError' });
});

testRule('no-async-function', {
    valid: [
        { name: 'accepts an arrow that returns an Effect', code: `import { Effect } from 'effect'; const read = () => Effect.gen(function* () { return yield* load; });` },
        { name: 'accepts a generator that is not async', code: `function* walk() { yield 1; }` },
        { name: 'accepts an async generator that ends with a value', code: `on('turn.step', {}, async function* ($, e, next) { return yield* next(e); });` },
    ],
    invalid: [
        {
            name: 'reports async arrows, declarations and methods',
            code: `const read = async () => fetch(url);\nasync function load() { return 1; }\nclass A { async run() { return 2; } }`,
            errors: [
                { messageId: 'steps', line: 1 },
                { messageId: 'steps', line: 2 },
                { messageId: 'steps', line: 3 },
            ],
        },
        {
            name: 'reports an async generator that only yields',
            code: `const pages = async function* () { yield 1; };\nasync function* walk(node) { yield* node.rows; return; }`,
            errors: [
                { messageId: 'elements', line: 1 },
                { messageId: 'elements', line: 2 },
            ],
        },
        { name: 'reports a result only an inner function returns', code: `async function* walk() { yield () => { return 1; }; }`, errors: [{ messageId: 'elements', line: 1 }] },
    ],
});

testRule('no-promise-in-callback', {
    valid: [
        { name: 'accepts a promise handler that passes resume to a helper', code: `import { Effect } from 'effect'; Effect.callback((resume) => { void pending.then(() => keep(resume)); });` },
        { name: 'accepts a promise handler that shadows resume', code: `import { Effect } from 'effect'; Effect.callback((resume) => { void Promise.resolve(1).then(() => { const resume = keep; return resume(2); }); });` },
        { name: 'accepts a listener that offers to the queue of a stream', code: `import { Queue, Stream } from 'effect'; Stream.callback((queue) => { host.on('x', (n) => Queue.offerUnsafe(queue, n)); });` },
    ],
    invalid: [
        {
            name: 'reports resume from a promise handler while allowing the same call from an event listener',
            code: `import { Effect } from 'effect';\nEffect.callback((resume) => {\nrun().then((n) => resume(Effect.succeed(n)));\nhost.once('ready', (n) => resume(Effect.succeed(n))); });`,
            errors: [{ messageId: 'settled', line: 3 }],
        },
        { name: 'reports passing resume directly to promise .then', code: `import { Effect } from 'effect';\nconst pending = Promise.resolve(Effect.succeed(1));\nEffect.callback<number>((resume) => { void pending.then(resume); });`, errors: [{ messageId: 'settled', line: 3 }] },
        {
            name: 'reports settling an aliased resume binding inside promise .then',
            code: `import { Effect } from 'effect';\nconst pending = Promise.resolve(Effect.succeed(1));\nEffect.callback<number>((resume) => { const finish = resume; void pending.then((effect) => finish(effect)); });`,
            errors: [{ messageId: 'settled', line: 3 }],
        },
        { name: 'reports a promise handler that offers to the queue of a stream', code: `import { Queue, Stream } from 'effect';\nStream.callback((queue) => {\nrun().then((n) => Queue.offerUnsafe(queue, n)); });`, errors: [{ messageId: 'settled', line: 3 }] },
    ],
});

testRule('require-abort-signal', {
    valid: [
        { name: 'accepts a signal passed through a Request', code: `import { Effect } from 'effect'; Effect.tryPromise({ try: async (signal) => (await fetch(new Request('https://example.test', { signal }))).json(), catch: wrap });` },
        { name: 'accepts a signal combined with another', code: `import { Effect } from 'effect'; Effect.promise((signal) => fetch('https://example.test', { signal: AbortSignal.any([external, signal]) })).pipe(Effect.timeout('2 seconds'));` },
        { name: 'accepts options built from the signal', code: `import { Effect } from 'effect'; Effect.promise((signal) => fetch('https://example.test', configured(signal))).pipe(Effect.timeout('2 seconds'));` },
        { name: 'accepts a signal held under another name', code: `import { Effect } from 'effect'; Effect.promise((signal) => { observe(signal); const requestSignal = signal; return fetch('https://example.test', { signal: requestSignal }); }).pipe(Effect.timeout(100));` },
        { name: 'accepts a request beside a callback the caller supplies', code: `import { Effect } from 'effect'; const load = (read) => { fetch('https://example.test'); return Effect.tryPromise(read); };` },
        { name: 'accepts a request built outside the module', code: `import { Effect } from 'effect'; Effect.promise(() => fetch(request));` },
        { name: 'accepts an external signal without a timeout', code: `import { Effect } from 'effect'; Effect.promise(() => fetch(request, { signal: external }));` },
        { name: 'ignores a fetch method of another object', code: `import { Effect } from 'effect'; Effect.promise(() => deferredContainer.fetch('https://example.test'));` },
        { name: 'ignores a call that supports no signal', code: `import { Effect } from 'effect'; Effect.promise(() => watchSdk()).pipe(Effect.timeout('2 seconds'));` },
        { name: 'accepts a named callback that forwards its signal', code: `import { Effect } from 'effect'; import { promises } from 'node:fs'; function raw(signal: AbortSignal) { return promises.readFile(path, { signal }); } Effect.promise(raw);` },
    ],
    invalid: [
        ...SIGNALLED.map(({ source, name, text }) => ({ name: `reports ${name} without the signal it takes`, code: `import { Effect } from 'effect';\nimport { ${name} } from '${source}';\nEffect.promise(() => ${name}(${text})).pipe(Effect.timeout('2 seconds'));`, errors: 1 })),
        { name: 'reports a fetch reached through self', code: `import { Effect } from 'effect';\nEffect.tryPromise(() => self.fetch('https://example.test')).pipe(Effect.timeout('2 seconds'));`, errors: 1 },
        {
            name: 'reports readFile and fetch missing signals, including a Request overridden with null',
            code: `import { Effect } from 'effect';\nimport * as fs from 'node:fs/promises';\nEffect.promise(() => fs.readFile(path, 'utf-8'));\nfunction raw() { return fs.readFile(path); }\nEffect.tryPromise({ try: raw, catch: wrap });\nEffect.promise((signal) => fetch('https://example.test', { ...{ signal }, ...known, signal: undefined }));\nEffect.promise((signal) => fetch(new Request(endpoint, { signal }), { signal: null }));\nEffect.promise((signal) => fetch(new Request(endpoint, { signal }), { signal: undefined })).pipe(Effect.timeout(100));`,
            errors: [
                { messageId: 'dropped', line: 3, suggestions: null },
                { messageId: 'dropped', line: 4, suggestions: null },
                { messageId: 'dropped', line: 6, suggestions: null },
                { messageId: 'dropped', line: 7, suggestions: null },
            ],
        },
        {
            name: 'reports timeout or raceFirst when fetch ignores the Effect signal in favor of external, AbortSignal.timeout, AbortController, or sequence',
            code: `import { Effect, pipe } from 'effect';\nimport { setTimeout as wait } from 'node:timers/promises';\nEffect.timeoutOption('2 seconds')(Effect.promise(() => wait(50)));\npipe(Effect.promise(() => fetch('https://example.test', { signal: external })), Effect.map(convert), Effect.timeoutOption('2 seconds'));\nEffect.promise((signal) => { observe(signal); return fetch('https://example.test', { signal: AbortSignal.timeout(5_000) }); }).pipe(Effect.timeout(100));\nEffect.promise((signal) => { observe(signal); return fetch('https://example.test', { signal: new AbortController().signal }); }).pipe(Effect.timeout(100));\nEffect.promise((signal) => fetch('https://example.test', { signal: (observe(signal), external) })).pipe(Effect.timeout(100));\nEffect.promise((signal) => fetch(endpoint, { signal: [signal, external][1] })).pipe(Effect.timeout(100));\nEffect.raceFirst(Effect.succeed('stop'), Effect.promise(() => fetch('https://example.test', { signal: external })));\nEffect.promise((signal) => fetch(endpoint, { signal: [signal, external][0] })).pipe(Effect.timeout(100));`,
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
        {
            name: 'suggests a signal for fetch of a new URL',
            code: `import { Effect } from 'effect';\nimport { URL } from 'node:url';\nEffect.promise(() => fetch(new URL(endpoint)));`,
            errors: [{ messageId: 'dropped', line: 3, suggestions: [{ messageId: 'dropped', output: `import { Effect } from 'effect';\nimport { URL } from 'node:url';\nEffect.promise((signal) => fetch(new URL(endpoint), { signal }));` }] }],
        },
        {
            name: 'suggests a signal for fetch of a parsed URL',
            code: `import { Effect } from 'effect';\nimport { URL } from 'node:url';\nEffect.promise(() => fetch(URL.parse(endpoint)!));`,
            errors: [{ messageId: 'dropped', line: 3, suggestions: [{ messageId: 'dropped', output: `import { Effect } from 'effect';\nimport { URL } from 'node:url';\nEffect.promise((signal) => fetch(URL.parse(endpoint)!, { signal }));` }] }],
        },
        {
            name: 'suggests a signal for fetch of a parameter typed as URL',
            code: `import { Effect } from 'effect';\nimport { URL } from 'node:url';\nconst request = (url: URL) => Effect.promise(() => fetch(url));`,
            errors: [{ messageId: 'dropped', line: 3, suggestions: [{ messageId: 'dropped', output: `import { Effect } from 'effect';\nimport { URL } from 'node:url';\nconst request = (url: URL) => Effect.promise((signal) => fetch(url, { signal }));` }] }],
        },
        {
            name: 'suggests a signal for fetch of a parameter typed as string',
            code: `import { Effect } from 'effect';\nconst load = (url: string) => Effect.promise(() => fetch(url));`,
            errors: [{ messageId: 'dropped', line: 2, suggestions: [{ messageId: 'dropped', output: `import { Effect } from 'effect';\nconst load = (url: string) => Effect.promise((signal) => fetch(url, { signal }));` }] }],
        },
        {
            name: 'suggests a signal for fetch of a new Request',
            code: `import { Effect } from 'effect';\nEffect.promise(() => fetch(new Request('https://example.test')));`,
            errors: [{ messageId: 'dropped', line: 2, suggestions: [{ messageId: 'dropped', output: `import { Effect } from 'effect';\nEffect.promise((signal) => fetch(new Request('https://example.test'), { signal }));` }] }],
        },
        {
            name: 'suggests a signal for fetch of globalThis in Effect.tryPromise',
            code: `import { Effect } from 'effect';\nEffect.tryPromise(() => globalThis.fetch('https://example.test'));`,
            errors: [{ messageId: 'dropped', line: 2, suggestions: [{ messageId: 'dropped', output: `import { Effect } from 'effect';\nEffect.tryPromise((signal) => globalThis.fetch('https://example.test', { signal }));` }] }],
        },
        {
            name: 'suggests a signal for scheduler.wait',
            code: `import { Effect } from 'effect';\nimport { scheduler } from 'node:timers/promises';\nEffect.promise(() => scheduler.wait(50));`,
            errors: [{ messageId: 'dropped', line: 3, suggestions: [{ messageId: 'dropped', output: `import { Effect } from 'effect';\nimport { scheduler } from 'node:timers/promises';\nEffect.promise((signal) => scheduler.wait(50, { signal }));` }] }],
        },
        {
            name: 'suggests the declared signal under a timeout',
            code: `import { Effect } from 'effect';\nEffect.timeout(Effect.promise((signal) => { observe(signal); return fetch('https://example.test'); }), '2 seconds');`,
            errors: [{ messageId: 'timeout', line: 2, suggestions: [{ messageId: 'timeout', output: `import { Effect } from 'effect';\nEffect.timeout(Effect.promise((signal) => { observe(signal); return fetch('https://example.test', { signal }); }), '2 seconds');` }] }],
        },
        {
            name: 'suggests a signal under a held timeout',
            code: `import { Effect } from 'effect';\nconst short = Effect.timeout(10);\nshort(Effect.promise(() => fetch('https://example.test')));`,
            errors: [{ messageId: 'timeout', line: 3, suggestions: [{ messageId: 'timeout', output: `import { Effect } from 'effect';\nconst short = Effect.timeout(10);\nshort(Effect.promise((signal) => fetch('https://example.test', { signal })));` }] }],
        },
    ],
});
