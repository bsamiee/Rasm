import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-eager-acquire', {
    valid: [
        { name: 'accepts a socket opened in Effect.sync', code: `import { Effect } from 'effect'; const socket = Effect.sync(() => new WebSocket(endpoint));` },
        { name: 'accepts a session opened in acquisition', code: `import { Effect } from 'effect'; Effect.acquireUseRelease(Effect.sync(() => new Session()), use, close);` },
        { name: 'accepts a file opened in acquisition', code: `import { Effect } from 'effect'; import { open } from 'node:fs/promises'; Effect.acquireDisposable(Effect.promise(() => open(path)));` },
        { name: 'accepts a parameter that is already open', code: `import { Effect } from 'effect'; const capture = (host) => Effect.acquireRelease(Effect.succeed(host), detach);` },
        { name: 'accepts a member that is already open', code: `import { Effect } from 'effect'; Effect.acquireRelease(Effect.succeed(host.client), detach);` },
        { name: 'accepts a value another object looks up', code: `import { Effect } from 'effect'; Effect.acquireRelease(Effect.succeed(shared.lookup()), release);` },
        { name: 'accepts a URL, which opens nothing', code: `import { Effect } from 'effect'; Effect.acquireRelease(Effect.succeed(new URL(address)), record);` },
        { name: 'ignores a shadowed WebSocket', code: `import { Effect } from 'effect'; function x(WebSocket) { return Effect.succeed(new WebSocket(arg)); }` },
        { name: 'ignores a shadowed Worker', code: `import { Effect } from 'effect'; const scope = (Worker) => Effect.acquireRelease(Effect.succeed(new Worker(metadata)), detach);` },
        { name: 'ignores a shadowed Effect', code: `import { Effect } from 'effect'; const connect = (Effect) => Effect.acquireRelease(Effect.succeed(new Session()), close);` },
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
        { name: 'reports a worker opened before its acquisition returns it', code: `import { Effect } from 'effect';\nconst worker = new Worker(url);\nEffect.acquireUseRelease(Effect.sync(() => worker), dispatch, terminate);`, errors: [{ messageId: 'eager', line: 3, suggestions: null }] },
        {
            name: 'reports a worker thread held under two names',
            code: `import { Effect } from 'effect';\nimport { Worker as Thread } from 'node:worker_threads';\nconst started = new Thread(file);\nconst held = started;\nconst acquire = Effect.succeed(held);\nconst initial = acquire;\nEffect.acquireRelease(initial, terminate);`,
            errors: [{ messageId: 'eager', line: 5, suggestions: null }],
        },
        {
            name: 'reports a file promise opened before its acquisition returns it',
            code: `import { Effect } from 'effect';\nimport { open } from 'node:fs/promises';\nconst opening = open(path);\nEffect.acquireDisposable(Effect.tryPromise({ try: () => opening, catch: wrap }));`,
            errors: [{ messageId: 'eager', line: 4, suggestions: null }],
        },
        {
            name: 'suggests lazy construction of any class acquireDisposable receives',
            code: `import { Effect } from 'effect';\nEffect.acquireDisposable(Effect.succeed(new Session()));`,
            errors: [{ messageId: 'eager', line: 2, suggestions: [{ messageId: 'eager', output: `import { Effect } from 'effect';\nEffect.acquireDisposable(Effect.sync(() => new Session()));` }] }],
        },
    ],
});

testRule('no-single-read-cache', {
    valid: [
        { name: 'accepts a cached effect returned to a caller', code: `import { Effect } from 'effect'; function* pass() { const load = yield* Effect.cached(work); return { load }; }` },
        { name: 'accepts a cached effect read twice', code: `import { Effect } from 'effect'; function* pass() { const load = yield* Effect.cached(work); const first = yield* load; return [first, yield* load]; }` },
        { name: 'accepts a cached effect read in a loop', code: `import { Effect } from 'effect'; function* pass() { const load = yield* Effect.cached(work); for (; yield* load; ) { step(); } }` },
        { name: 'accepts a cached effect read in a nested generator', code: `import { Effect } from 'effect'; function* pass() { const load = yield* Effect.cached(work); return function* task() { yield* load; }; }` },
        { name: 'ignores a scoped cache', code: `import { ScopedCache } from 'effect'; function* pass() { const cache = yield* ScopedCache.make(options); return yield* ScopedCache.get(cache, key); }` },
        { name: 'ignores a shadowed Effect', code: `import { Effect } from 'effect'; function* pass(Effect) { const load = yield* Effect.cached(work); return yield* load; }` },
    ],
    invalid: [
        { name: 'reports a local Effect.cached yielded once in the same generator block', code: `import { Effect } from 'effect';\nfunction* pass() { const load = yield* work.pipe(Effect.cached); return yield* load; }`, errors: [{ messageId: 'single', line: 2 }] },
        { name: 'fixes Effect.flatten(Effect.cached(work)) directly to work', code: `import { Effect } from 'effect';\nconst direct = Effect.flatten(Effect.cached(work));`, output: `const direct = work;`, errors: [{ messageId: 'single', line: 2 }] },
        { name: 'reports a local Cache.make read once via Cache.get in the same generator block', code: `import { Cache } from 'effect';\nfunction* lookup() { const cache = yield* Cache.make(options); return yield* Cache.get(cache, key); }`, errors: [{ messageId: 'single', line: 2 }] },
    ],
});

testRule('prefer-service-layer', {
    valid: [
        { name: 'accepts an alias of a built layer', code: `import { Context, Layer } from 'effect'; class Job extends Context.Service<Job, Shape>()('Job') { static Live = Layer.build(owned); static Test = this.Live; }` },
        { name: 'accepts an alias of a static string', code: `import { Context, Layer } from 'effect'; class Logger extends Context.Service<Logger, Shape>()('Logger') { static Live = 'production'; static Test = Logger.Live; }` },
        { name: 'accepts two independent layers', code: `import { Context, Layer } from 'effect'; class Store extends Context.Service<Store, Shape>()('Store') { static layer = Layer.succeed(Store, live); static Test = Layer.succeed(Store, fake); }` },
        { name: 'accepts an alias of the layer of another class', code: `import { Context, Layer } from 'effect'; class Service extends Context.Service<Service, Shape>()('Service') { static layer = Layer.succeed(Service, live); static Test = Other.layer; }` },
        { name: 'accepts a member that extends its own layer', code: `import { Context, Layer } from 'effect'; class Service extends Context.Service<Service, Shape>()('Service') { static layer = Layer.succeed(Service, live); static mock = () => this.layer.pipe(Layer.provide(fake)); }` },
        { name: 'accepts a local factory built inside a ManagedRuntime', code: `import { Effect, Layer, ManagedRuntime } from 'effect'; import { makeStore } from './adapter'; Layer.unwrap(Effect.gen(function* () { return Layer.succeed(Store)(makeStore(host)); })).pipe(ManagedRuntime.make);` },
        { name: 'accepts a factory supplied as the service', code: `import { Layer } from 'effect'; import { makeItem } from './items'; Layer.succeed(Factory, makeItem);` },
        { name: 'accepts a local factory in Effect.succeed', code: `import { Effect } from 'effect'; import { makeList } from '#/list'; Effect.succeed(makeList());` },
        { name: 'accepts a factory of an external package', code: `import { Layer } from 'effect'; import { makeStore } from 'library'; Layer.effect(Store, makeStore());` },
        { name: 'allows local factory construction inside a test filename', code: `import { Layer } from 'effect'; import { makeStore } from './store'; Layer.sync(Store, makeStore);`, filename: 'store.test.ts' },
        { name: 'allows constructing a local factory when Layer is not imported from effect', code: `import { makeStore } from './store'; const build = Layer.effect(Store, makeStore());` },
    ],
    invalid: [
        {
            name: 'reports a static layer alias typed as Layer.Layer on the target or alias property',
            code: `import { Layer } from 'effect';\nclass Cache { static Live: Layer.Layer<Cache> = build(); static Stub = Cache.Live; }\nclass Pool { static Live = build(); static Stub: Layer.Layer<Pool> = Pool.Live; }`,
            errors: [
                { messageId: 'alias', line: 2 },
                { messageId: 'alias', line: 3 },
            ],
        },
        {
            name: 'reports direct and zero-arg arrow aliases of a static service layer',
            code: `import { Context as C, Layer } from 'effect';\nclass Store extends C.Service<Store, Shape>()('Store') {\nstatic Live = Layer.succeed(Store, live);\nstatic Test = Store.Live;\nstatic layerMock = () => this.Live;\n}`,
            errors: [
                { messageId: 'alias', line: 4 },
                { messageId: 'alias', line: 5 },
            ],
        },
        { name: 'reports a zero-arg arrow alias of a Layer.effect().pipe(Layer.provide(...)) static property', code: `import { Layer } from 'effect';\nclass Database { static layer = Layer.effect(Db, open).pipe(Layer.provide(deps)); static Fake = () => this.layer; }`, errors: [{ messageId: 'alias', line: 2 }] },
        {
            name: 'reports local make* factory passed to Layer.sync, Layer.effect, curried Layer.succeed, and Effect.provideServiceEffect',
            code: `import { Effect, Layer } from 'effect';\nimport { makeStore, makeStore as connect } from './store';\nimport { makeCache } from '#/cache';\nLayer.sync(Store, makeStore);\nLayer.effect(Store, connect(config));\nEffect.provideServiceEffect(Cache, makeCache());\nLayer.succeed(Cache)(makeCache(config));`,
            errors: [
                { messageId: 'layer', line: 4 },
                { messageId: 'layer', line: 5 },
                { messageId: 'layer', line: 6 },
                { messageId: 'layer', line: 7 },
            ],
        },
        {
            name: 'reports local make* factory deferred inside a callback nested under ManagedRuntime.make',
            code: `import { Layer, ManagedRuntime } from 'effect';\nimport { makeStore } from './store';\nManagedRuntime.make(Layer.succeed(Factory, () => Layer.sync(Store, makeStore)));`,
            errors: [{ messageId: 'layer', line: 3 }],
        },
    ],
});
