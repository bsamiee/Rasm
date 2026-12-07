# [REACTIVITY]

## [01]-[CLIENTS]

Atoms hold derived state in an `AtomRegistry` that `effect/ui` components read via `UiAtom`, and `Reactivity` keys connect each write to reads it invalidates. Client services over a contract derive one atom per call:

```ts
class SiteClient extends AtomHttpApi.Service<SiteClient>()('@app/editor/state/SiteClient', { api: Api, httpClient: FetchHttpClient.layer }) {}

const recoveryRequest = SiteClient.query('assets', 'recovery', { reactivityKeys: ['recovery'] });
const discardRequest = SiteClient.runtime.fn((id: string) => SiteClient.use((api) => api.assets.discard({ params: { id } })), { reactivityKeys: ['recovery'] });
```

`Api` is an `HttpApi` holding an `assets` group, and writing an id to `discardRequest` reruns `recoveryRequest` once the discard succeeds:
- `AtomRpc.Service<Self>()(id, { group, protocol })` derives `query` and `mutation` over an `RpcGroup`, stream queries yielding a pull atom
- `AtomHttpApi.Service` derives `query` and `mutation`; both services' queries accept `staleTime`, `timeToLive`, and `serializationKey`
- Keys invalidate after a success alone, and a write whose failure also changes server state runs `Effect.tapError(() => Reactivity.invalidate(keys))`
- `{ assets: [id] }` keys invalidate `assets` and `assets:<id>`, and `Atom.withReactivity(keys)` attaches keys to any atom
- Interfaces merged into `Reactivity.Keys` type every key

## [02]-[ATOMS]

State an atom holds selects its constructor:

| [INDEX] | [STATE]                          | [ATOM]                                                                                   |
| :-----: | :------------------------------- | :--------------------------------------------------------------------------------------- |
|  [01]   | Value a view writes              | `Atom.make(initial)`                                                                     |
|  [02]   | Value derived from other atoms   | `Atom.make((get) => ...)`, `Atom.mapResult`                                              |
|  [03]   | Effect result over a service     | `Client.runtime.atom(effect)`, `Atom.runtime(layer).atom`                                |
|  [04]   | Write running an effect          | `runtime.fn((arg, get) => effect, { reactivityKeys })`                                   |
|  [05]   | Server read and write            | `Client.query`, `Client.mutation`                                                        |
|  [06]   | Browser storage or URL parameter | `Atom.kvs({ runtime, key, schema, defaultValue })`, `Atom.searchParam(name, { schema })` |
|  [07]   | External store                   | `Atom.make` with `get.addFinalizer(store.subscribe(...))`                                |

Atoms dispose when no component mounts them:
- `Atom.keepAlive` holds one for the registry's life, `Atom.setIdleTTL(d)` for `d` after its last reader
- `keepAlive` atoms over `Effect.acquireRelease` share one resource among their readers
- `Atom.family(key => atom)` memoizes atoms by key
- `runtime.fn` atoms interrupt a write on the next unless `concurrent: true`, and writing `Atom.Reset` or `Atom.Interrupt` resets or cancels one
- `Atom.writable(read, write, refresh)` declares a writable atom over a request atom; `runtime.fn` edits it via `get.registry.update` and `Optic`
- `Atom.swr({ staleTime })`, `withRefresh(d)`, `debounce(d)`, `optimistic`, and `withEquality(eq)` set refresh, update, and notify policies
- `AtomRegistry.layer` and `Reactivity.layer` provide services outside UI hosts; `AtomRegistry.has`, `Atom.get`, and `Atom.getResult` inspect atoms
- `AsyncResult.builder(result).onInitial(f).onSuccess(f).onErrorTag(tag, f).render()` renders a result
- Failed results keep their last success in `previousSuccess`

## [03]-[UI_BRIDGE]

`UiAtom` in `effect/ui` bridges `effect/reactivity` atoms into `effect/ui` components without third-party UI hooks:
- `UiAtom.share(atom, { name, schema? })` exposes a single atom to components listing it in `reads` without an ancestor provider
- `UiAtom.family(family, { name, schema? })` binds a keyed `Atom.family` into `effect/ui` subscriptions per key via `select`
- `UiAtom` does not dehydrate during SSR (`HtmlServer.renderToHtml`); pass initial data as root `props` (`includeProps: true`, `decodeProps`)
- SSR root state lives in root `Model` and `shares`; client-only async queries and mutations stay in `AtomHttpApi.Service` or `AtomRpc.Service`
