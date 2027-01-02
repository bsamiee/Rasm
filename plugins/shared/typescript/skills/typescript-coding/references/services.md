# [SERVICES]

## [01]-[SERVICE_KEYS_AND_REFERENCES]

`Context.Service` classes derive their shape from `make`, which resolves dependencies once and leaves each operation's `R` empty:

```ts
import { Context, Duration, Effect, FileSystem, Layer } from 'effect';

const ReadTimeout = Context.Reference<Duration.Duration>('@app/ReadTimeout', { defaultValue: () => Duration.seconds(30) });

class Documents extends Context.Service<Documents>()('@app/Documents', {
    make: Effect.fnUntraced(function* (root: string) {
        const fs = yield* FileSystem.FileSystem;
        const timeout = yield* ReadTimeout;
        return { read: Effect.fn('Documents.read')((id: string) => Effect.timeout(fs.readFileString(`${root}/${id}`), timeout)) };
    }),
}) {
    static readonly layer = (root: string) => Layer.effect(this, this.make(root));
}
```

- Services own their layers as statics, `layer` ready to use and `layer<Variant>` for another implementation in the same module
- `layerNoDeps` leaves out services of the same package where a caller replaces one, and `layer` provides them to it
- Implementations a caller chooses, or ones importing a package of their own, take a module each beside the contract
- `Context.Service<Self, Shape>()('@pkg/Name')` states the shape where hosts implement it without a shared `make`
- Callers reach one operation through `Documents.use(({ read }) => read(id))`, `useSync` for a synchronous member
- `Context.Reference` holds a setting with a default, set for a scope by `Layer.succeed` and for one effect by `Effect.provideService`
- `Effect.updateService(Key, f)` derives a service for one effect from the one provided
- `Effect.context<Exclude<R, Request>>()` captures context where a callback registers, `Context.merge` adding each request's services
- `Context.pick` and `Context.omit` narrow a captured context

## [02]-[CONFIGURATION]

`Config` decodes external settings while a layer builds, so a missing or invalid value fails startup with `ConfigError`:

```ts
import { Config, ConfigProvider, Effect, Layer } from 'effect';

const Settings = Config.all({
    root: Config.NonEmptyString('root'),
    port: Config.withDefault(Config.Port('port'), 443),
    token: Config.Redacted('token'),
    mirror: Config.option(Config.URL('mirror')),
}).pipe(Config.nested('storage'));
const DocumentsLive = Layer.unwrap(Effect.map(Settings, ({ root }) => Documents.layer(root)));

const Environment = ConfigProvider.layer(ConfigProvider.fromEnv().pipe(ConfigProvider.nested('app'), ConfigProvider.constantCase));
```

- Libraries name neutral paths (`storage.root`), and the root maps them to its source (`APP_STORAGE_ROOT`)
- `Config.option` and `Config.withDefault` cover absence alone, an invalid value still failing, while `Config.orElse` recovers from both
- `Config.schema(S, path)` decodes a structured setting
- `ConfigProvider.fromUnknown`, `fromDotEnv`, and `fromDir` read host objects, dotenv files, and mounted secrets
- `ConfigProvider.layerAdd` puts a provider behind the current one, `{ asPrimary: true }` before it
- `Layer.unwrap` over a table of layers keyed by `Schema.Literals` selects an implementation from a setting

## [03]-[SCOPED_LIFETIMES]

Each resource belongs to the `Scope` as long as its use:

| [INDEX] | [LIFETIME]     | [CONSTRUCTION]                                                         |
| :-----: | :------------- | :--------------------------------------------------------------------- |
|  [01]   | Application    | Acquired inside `make`, released as the root layer closes              |
|  [02]   | Single call    | `Effect.scoped` as a trailing argument of `Effect.fn`                  |
|  [03]   | Lazy first use | `Effect.cached(Scope.provide(acquire, yield* Effect.scope))` in `make` |
|  [04]   | Hot swap       | `ScopedRef.set(ref, acquire)`, acquiring before the prior value closes |
|  [05]   | Background     | `Effect.forkScoped` in `make`, interrupted at teardown                 |

- `Effect.acquireDisposable` takes `Disposable` and `AsyncDisposable` handles, `Effect.acquireRelease(acquire, (resource, exit) => release)` others
- `Effect.addFinalizer((exit) => …)` registers cleanup without a resource
- Scoped mutable handles guard host operations behind `Semaphore.make(1)` or `Pool` in place of exposing mutable host state
- Operations taking an optional scoped resource from callers type or reject mismatches in place of silent fallback allocation

## [04]-[LAYERS_AND_DYNAMIC_GRAPHS]

Layers compose into one graph at the entry point, where a missing requirement fails compilation:

| [INDEX] | [COMBINATOR]                    | [PROVIDED_OUTPUTS]                                        |
| :-----: | :------------------------------ | :-------------------------------------------------------- |
|  [01]   | `Layer.mergeAll(a, b)`          | Outputs and open requirements of every listed layer       |
|  [02]   | `a.pipe(Layer.provide(b))`      | Outputs of `a`, with `b` satisfying `a` and staying inner |
|  [03]   | `a.pipe(Layer.provideMerge(b))` | Outputs of `a` and `b`                                    |

Requests that pick a graph at runtime share built layers by key:

```ts
import { Effect, LayerMap, LayerRef } from 'effect';

class Tenants extends LayerMap.Service<Tenants>()('@app/Tenants', { lookup: layer, idleTimeToLive: '5 minutes' }) {}
const readFor = (tenant: string, id: string) => Documents.use(({ read }) => read(id)).pipe(Effect.provide(Tenants.get(tenant)));

class Primary extends LayerRef.Service<Primary>()('@app/Primary', { layer: layer('primary'), idleTimeToLive: '10 minutes' }) {}
```

- `provide` and `provideMerge` take an array too, building its layers concurrently
- Layers memoize by reference, so one `const` holds a factory's result shared by consumers, and `Layer.fresh` builds another instance
- Libraries leave a replaceable dependency in the layer's requirements for each entry point to supply
- `Tenants.invalidate(key)` and `Primary.invalidate` rebuild at the next use, `Primary.refresh` at once
- `Layer.tap` observes built services, and `Layer.build` hands them to foreign callbacks inside a `Scope`

## [05]-[MANAGED_RUNTIMES]

Hosts that call in from outside hold one `ManagedRuntime`, built from the composed layer:
- `runtime.runPromise(effect, { signal })` runs one host event and interrupts with its signal
- `await using runtime = ManagedRuntime.make(layer)` releases scopes at block end, `runtime.dispose()` at a host's shutdown hook
- Runtimes keep a failed layer build, so a host that retries startup makes a new runtime
- `Effect.runPromiseWith(context)` and `Effect.runSyncWith(context)` run a synchronous host callback under captured context
