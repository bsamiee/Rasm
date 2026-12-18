import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('prefer-service-layer', {
    valid: [
        {
            name: 'allows aliasing a Layer.build result, a non-layer static string, or a different service layer',
            code: `import { Context, Layer } from 'effect'; class Job extends Context.Service<Job, Shape>()('Job') { static Live = Layer.build(owned); static Test = this.Live; } class Logger extends Context.Service<Logger, Shape>()('Logger') { static Live = 'production'; static Test = Logger.Live; static Fake = Layer.succeed(Logger, fake); } class Service extends Context.Service<Service, Shape>()('Service') { static layer = Layer.succeed(Service, live); static Test = Other.layer; static mock = () => this.layer.pipe(Layer.provide(fake)); }`,
        },
        {
            name: 'allows constructing a local factory inside a ManagedRuntime composition root',
            code: `import { Context, Effect, Layer, ManagedRuntime } from 'effect'; import { makeStore } from './adapter'; class Store extends Context.Service<Store, Shape>()('Store') { static layer = Layer.succeed(Store, live); static Test = Layer.succeed(Store, fake); } Layer.unwrap(Effect.gen(function* () { return Layer.succeed(Store)(makeStore(host)); })).pipe(ManagedRuntime.make);`,
        },
        {
            name: 'allows passing a factory function uninvoked to Layer.succeed, using Effect.succeed, external packages, or non-Effect Layer',
            code: `import { Effect, Layer } from 'effect'; import { makeItem } from './items'; import { makeList } from '#/list'; import { makeStore } from 'library'; Layer.succeed(Factory, makeItem); Effect.succeed(makeList()); Layer.effect(Store, makeStore());`,
        },
        { name: 'allows local factory construction inside a test filename', filename: 'store.test.ts', code: `import { Layer } from 'effect'; import { makeStore } from './store'; Layer.sync(Store, makeStore);` },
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
