# [UI_REACTIVITY]

`effect/reactivity` modules and the `UiAtom` bridge connecting reactive atom graphs with `effect/ui` components.

## [01]-[MODULES]

| [INDEX] | [MODULE]       | [CAPABILITY]                                                                                   |
| :-----: | :------------- | :--------------------------------------------------------------------------------------------- |
|  [01]   | `Atom`         | `make`, `readable`, `writable`, `fn`, `fnSync`, `pull`, `family`, `runtime`, `kvs`             |
|  [02]   | `Atom` (async) | `searchParam`, `swr`, `optimistic`, `optimisticFn`, `batch`, `serializable`, `withServerValue` |
|  [03]   | `AtomRegistry` | `make`, `layer`, `layerOptions`, `mount`, `toStream`, `toStreamResult`, `getResult`            |
|  [04]   | `AtomRef`      | Fine-grained mutable reference container with key and property projection                      |
|  [05]   | `AsyncResult`  | `Initial`, `Success`, `Failure`, `waiting`, `builder`, `match`, `Schema`                       |
|  [06]   | `Reactivity`   | Key-based invalidation (`Atom.withReactivity(keys)`, `Reactivity.invalidate`)                  |
|  [07]   | `AtomHttpApi`  | Reactive query and mutation atoms derived directly from an `HttpApi`                           |
|  [08]   | `AtomRpc`      | Reactive query and mutation atoms derived directly from an `RpcGroup`                          |
|  [09]   | `Hydration`    | `dehydrate`, `toValues`, and `hydrate` for serializable `Atom` graphs                          |

## [02]-[ATOM_LIFECYCLE_AND_STREAMING]

- Create keyed caches with `Atom.family` and keep atoms alive with `Atom.keepAlive` or `Atom.setIdleTTL`; default atoms auto-dispose when unused
- Derive service-backed atoms from `Atom.runtime(Layer)` to share one memoized `ManagedRuntime` across reads
- Check keys on an `AtomRegistry` via `registry.has(atomOrKey)` and stage values via `registry.setSerializable(key, encoded)` without evaluating
- Convert atoms into Effect streams or effects with `Atom.toStream`, `Atom.toStreamResult`, and `Atom.getResult` (or `AtomRegistry.*` counterparts)
- Supply server initial values via `Atom.withServerValue`, `Atom.withServerValueInitial`, and `Atom.getServerValue`
- Transfer serializable atoms across SSR via `Atom.serializable`, `Hydration.dehydrate`, `Hydration.toValues`, and `Hydration.hydrate`

## [03]-[UI_ATOM_BRIDGE_AND_SSR]

- Connect an `Atom` or `Atom.family` to `effect/ui` components with `UiAtom.share(atom, { name, schema? })` and `UiAtom.family`
- Readers list the `SharedKey` in `reads` (requiring `AtomRegistry` in `R`); `.set(value)` and `.refresh()` return `UiAtom.Write` commands for `$.run`
- `UiAtom` state does not dehydrate inside `HtmlServer.renderToHtml` `state`
- Pass SSR bootstrap data in root `props` with `includeProps: true` (via `HtmlHydrate.decodeProps`) or preload via `Hydration.hydrate`

```ts
import { Schema } from 'effect';
import { Atom } from 'effect/reactivity';
import { Component, UiAtom } from 'effect/ui';

const FilterAtom = Atom.make('all').pipe(Atom.keepAlive);
const SharedFilter = UiAtom.share(FilterAtom, { name: 'catalog/filter' });

const FilterBadge = Component.define({
    name: 'FilterBadge',
    model: Schema.Struct({}),
    message: Schema.Never,
    reads: { filter: SharedFilter },
}).make({
    init: ($) => $.set({}),
    update: ($) => $.model,
    view: (h) => h.el('span', h.reads.filter),
});

export { FilterBadge };
```
