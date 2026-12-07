# [SERVICES]

## [01]-[SERVICE_KEYS_AND_REFERENCES]

Declare dependencies as `Context.Service` classes, reading the service shape through `Service['Service']` and accessing single operations with `use` or `useSync`:

```ts
import { Context, Effect, Layer } from 'effect';

const ClockLimit = Context.Reference<number>('@app/ClockLimit', {
    defaultValue: () => 30_000,
});

class DocumentStore extends Context.Service<DocumentStore>()('@app/DocumentStore', {
    make: Effect.fnUntraced(function* (options: { readonly namespace: string }) {
        const limit = yield* ClockLimit;
        const read = Effect.fn('DocumentStore.read')(function* (id: string) {
            return { key: `${options.namespace}:${id}`, timeoutMs: limit };
        });
        return { read };
    }),
}) {
    static readonly layer = (options: { readonly namespace: string }) => Layer.effect(this, this.make(options));
}

type DocumentStoreShape = DocumentStore['Service'];
```

- Derive service shapes directly from `make`, closing over build-time dependencies and keeping call-site `R` empty
- State explicit shapes (`Context.Service<Self, Shape>()('@pkg/Name')`) only when roots supply host implementations without shared `make`
- Resolve fixed environment capabilities inside `make`, failing layer construction once instead of checking per call
- Use `Context.Reference` for fiber-scoped configuration with deterministic `defaultValue`, overriding via `Layer.succeed` or `Effect.provideService`
- Update a single service within a sub-effect through `Effect.updateService(Key, f)` in place of manual extraction and re-provision
- Capture context at callback registration via `yield* Effect.context<Exclude<R, Request>>()`, merging request services via `Context.merge`
- Attach metadata to contracts via `Context.Reference` annotations, deriving narrowed sets with `Context.pick` and `Context.omit`

## [02]-[CONFIGURATION]

Decode environment and external settings once during layer construction with `Config`, failing startup on missing or invalid values with `ConfigError`:

```ts
import { ByteSize, Config, ConfigProvider, Effect, Layer, Redacted } from 'effect';

const StorageConfig = Config.all({
    endpoint: Config.URL('endpoint'),
    port: Config.Port('port').pipe(Config.withDefault(443)),
    maxUpload: Config.ByteSize('maxUpload').pipe(Config.withDefault(ByteSize.fromStringUnsafe('10 MiB'))),
    token: Config.Redacted('token'),
    publicBase: Config.option(Config.URL('publicBase')),
}).pipe(Config.nested('storage'));

const provider = ConfigProvider.fromEnv().pipe(
    ConfigProvider.nested('app'),
    ConfigProvider.constantCase,
    ConfigProvider.orElse(ConfigProvider.fromEnv()),
);

const StorageLayer = Layer.unwrap(
    Effect.map(StorageConfig, (config) =>
        Layer.succeed(DocumentStore, {
            read: (id) => Effect.succeed({ key: `${config.endpoint.origin}/${id}:${Redacted.value(config.token).length}`, timeoutMs: config.port }),
        }),
    ),
);
```

- Use typed `Config` constructors (`String`, `Duration`, `Port`, `URL`, `ByteSize`, `LogLevel`, `Redacted`, `Literals`, `Array`, `Record`)
- Decode structured settings with `Config.schema(S, path)` in place of parsing environment strings manually
- Use `Config.option` for optional keys (failing on invalid values), `Config.withDefault` for defaults, and `Config.orElse` for fallbacks
- Keep library paths neutral (`storage.endpoint`), applying `ConfigProvider.nested` and `ConfigProvider.constantCase` at roots
- Load host objects via `ConfigProvider.fromUnknown`, dotenv files via `fromDotEnv`, and mounted secrets via `fromDir`
- Install root providers via `ConfigProvider.layer(provider)` or extend existing providers via `ConfigProvider.layerAdd(provider, { asPrimary })`
- Select implementation layers dynamically from config through `Layer.unwrap` over a typed lookup table keyed by `Schema.Literals`

## [03]-[SCOPED_LIFETIMES]

Bind every resource to an explicit `Scope` matching its required lifetime; never use `Effect.acquireUseRelease`:

| [INDEX] | [LIFETIME]     | [CONSTRUCTION]                                                          |
| :-----: | :------------- | :---------------------------------------------------------------------- |
|  [01]   | Application    | Acquire inside layer `make`; closes when root layer shuts down          |
|  [02]   | Single call    | Pass `Effect.scoped` as trailing transform of `Effect.fn`               |
|  [03]   | Lazy first use | `Effect.cached(Scope.provide(acquire, yield* Effect.scope))` in `make`  |
|  [04]   | Teardown hook  | `Effect.addFinalizer((exit) => …)` in owning scope                      |
|  [05]   | Hot swap       | `ScopedRef.set(ref, acquire)` acquires replacement before closing prior |

- Acquire `Disposable` or `AsyncDisposable` handles through `Effect.acquireDisposable`, running native dispose methods on scope close
- Acquire handles requiring custom cleanup through `Effect.acquireRelease(acquire, (resource, exit) => release)`
- Fork background warmups inside `make` with `Effect.forkScoped`, letting layer startup proceed while teardown cancels the fiber
- Read scoped handles strictly within their owning scope; promote acquisition to a longer-lived scope when values must outlive a single call

## [04]-[LAYERS_AND_DYNAMIC_GRAPHS]

Compose layers into one dependency graph at the composition root, failing compilation on missing requirements:

| [INDEX] | [COMBINATOR]                         | [PROVIDED_OUTPUTS]                                        |
| :-----: | :----------------------------------- | :-------------------------------------------------------- |
|  [01]   | `Layer.mergeAll(a, b)`               | Outputs and open requirements of every listed layer       |
|  [02]   | `a.pipe(Layer.provide(b))`           | Outputs of `a`; `b` satisfies `a` and stays internal      |
|  [03]   | `a.pipe(Layer.provideMerge(b))`      | Outputs of both `a` and `b`; `b` stays visible to callers |
|  [04]   | `a.pipe(Layer.provide([b, c]))`      | Outputs of `a`; `b` and `c` build concurrently, hidden    |
|  [05]   | `a.pipe(Layer.provideMerge([b, c]))` | Outputs of `a`, `b`, and `c` built concurrently           |

```ts
import { LayerMap, LayerRef } from 'effect';

class TenantStores extends LayerMap.Service<TenantStores>()('@app/TenantStores', {
    lookup: (tenantId: string) => DocumentStore.layer({ namespace: tenantId }),
    idleTimeToLive: '5 minutes',
}) {}

class DynamicStore extends LayerRef.Service<DynamicStore>()('@app/DynamicStore', {
    layer: DocumentStore.layer({ namespace: 'primary' }),
    idleTimeToLive: '10 minutes',
}) {}
```

- Bind shared layer factory calls to one `const` for reference memoization; wrap with `Layer.fresh` when consumers require distinct instances
- Keep swappable dependencies open in library layer requirements, letting each entry point supply concrete implementations
- Use `LayerMap.Service` or `LayerMap.fromRecord` when request keys select dynamic sub-graphs with automatic `idleTimeToLive` eviction
- Use `LayerRef.make` (instance `ref.invalidate` / `ref.refresh`) or `LayerRef.Service` (static `ServiceClass.invalidate`) for lazy rebuildable graphs
- Observe built services at startup with `Layer.tap`, and use `Layer.build` inside a `Scope` when handing services to foreign callbacks

## [05]-[MANAGED_RUNTIMES]

Execute composed layers strictly at application entry points; library modules never call `Effect.runSync` or `Effect.runPromise`:
- Run long-lived host event integrations through `ManagedRuntime.make(layer)`, executing each event with `runtime.runPromise(effect, { signal })`
- Bind short-lived runtimes with `await using runtime = ManagedRuntime.make(layer)`, releasing scopes via `Symbol.asyncDispose` on exit
- Call `runtime.dispose()` on shutdown; subsequent runs on a disposed runtime die with a disposal defect
- Reset and recreate a `ManagedRuntime` at host boundaries if initial layer construction failed and later events must retry startup
- Capture context with `Effect.runPromiseWith` or `Effect.runSyncWith` inside running effects when bridging synchronous host callbacks
- Route process entrypoints (`NodeRuntime.runMain`), fetch adapters, and UI mounts to `typescript:node`, `typescript:transport`, and `typescript:ui`
