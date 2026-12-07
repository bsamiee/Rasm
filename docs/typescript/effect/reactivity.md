# [EFFECT_REACTIVITY]

Fine-grained reactive atoms, registry lifecycle, key-based invalidation, HTTP/RPC atom bridges, and `effect/ui` `UiAtom` sharing over `effect/reactivity` 4.2.1.

## [01]-[CORE_MODULES]

`effect/reactivity` exports 8 modules:

| [INDEX] | [MODULE]       | [ROLE]                                                                                                |
| :-----: | :------------- | :---------------------------------------------------------------------------------------------------- |
|  [01]   | `Atom`         | Reactive values (`make`, `readable`, `writable`, `family`, `runtime`, `withReactivity`, `setIdleTTL`) |
|  [02]   | `AtomRegistry` | Graph store (`layer`, `get`, `set`, `update`, `modify`, `has`, `mount`, `refresh`, `subscribe`)       |
|  [03]   | `AtomRef`      | Mutable observable references with property subscriptions                                             |
|  [04]   | `AsyncResult`  | Tagged async state (`Initial`, `Success`, `Failure`) with `waiting` stale flag                        |
|  [05]   | `Reactivity`   | Key-based invalidation bus (`mutation`, `query`, `stream`, `invalidate`, `layer`)                     |
|  [06]   | `AtomHttpApi`  | Derives reactive query and mutation atoms from `effect/http-api` clients                              |
|  [07]   | `AtomRpc`      | Derives reactive query and mutation atoms from `effect/rpc` clients                                   |
|  [08]   | `Hydration`    | `dehydrate`, `hydrate`, `toValues`, `DehydratedAtom` for explicit registry snapshots                  |

Registry and atom semantics:
- `AtomRegistry.has(atomOrKey)` checks initialized or staged (`setSerializable`, `Hydration.hydrate`) entries without evaluating atoms
- `Atom.runtime` and `Atom.context` bind `Layer` services returning `AsyncResult`; `Atom.Reset` and `Atom.Interrupt` control runs
- `Atom.withReactivity(keys)` binds an atom to `Reactivity.invalidate(keys)` events emitted by `Reactivity.mutation`
- Atoms without `Atom.keepAlive` or an idle TTL (`setIdleTTL`) unmount and reset when the last subscriber disconnects

## [02]-[UI_ATOM_BRIDGE]

`UiAtom` in `effect/ui` connects `effect/reactivity` atoms to MVU components without ancestor providers:
- `UiAtom.share(atom, { name, schema? })` produces a `SharedKey` (`UiAtom.Shared` or `UiAtom.Writable`) listed in a component's `reads`
- Readers resolve `AtomRegistry` from their own services; subtrees given distinct `AtomRegistry` layers stay isolated
- `UiAtom.Writable.set(value)` and `UiAtom.Shared.refresh()` return silent `UiAtom.Write` commands (`${name}.set`, `${name}.refresh`)
- `UiAtom.family(family, { name, schema? })` shares a parameterized `Atom.family` as one key where readers pick members via `select(model, props)`
- `Story` and `Scene` tests override shared atom values directly via `.shared(Key, value)`
- `UiAtom` state does not SSR-dehydrate via `HtmlServer.serializeState`; pass bootstrap data as root `props` (`includeProps: true`)
