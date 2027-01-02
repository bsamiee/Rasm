# [UI_REACTIVITY]

Atoms hold derived values that components of separate trees read.

## [01]-[MODULES]

`effect/reactivity` computes a graph inside an `AtomRegistry`, which owns every value and its lifetime:

| [INDEX] | [MODULE]       | [CAPABILITY]                                                                        |
| :-----: | :------------- | :---------------------------------------------------------------------------------- |
|  [01]   | `Atom`         | Values, effects, streams, functions, and state in storage or a search parameter     |
|  [02]   | `AtomRegistry` | Reads, writes, and mounts of atoms from Effect code                                 |
|  [03]   | `AtomRef`      | Mutable value with a reference to each of its properties                            |
|  [04]   | `AsyncResult`  | `Initial`, `Success`, or `Failure` of an effect, with `waiting` during its next run |
|  [05]   | `Reactivity`   | Keys a mutation publishes and a query refreshes on                                  |
|  [06]   | `AtomHttpApi`  | Queries and mutations derived from an `HttpApi`                                     |
|  [07]   | `AtomRpc`      | Queries and mutations derived from an `RpcGroup`                                    |
|  [08]   | `Hydration`    | Transfer of serializable atoms between registries                                   |

## [02]-[ATOM_LIFECYCLE_AND_STREAMING]

`Atom.runtime` builds a layer once for every atom made from it, and `Atom.family` keeps one atom per argument:

```ts
import { Context, Effect, Layer } from 'effect';
import { Atom } from 'effect/reactivity';

class Rates extends Context.Service<Rates, { readonly find: (currency: string) => Effect.Effect<number> }>()('@app/Rates') {}

const Live = Atom.runtime(Layer.succeed(Rates, { find: () => Effect.succeed(1) }));

const rateOf = Atom.family((currency: string) => Live.atom(Rates.use((rates) => rates.find(currency))).pipe(Atom.setIdleTTL('5 minutes')));

const priceOf = Atom.family((currency: string) => Atom.mapResult(rateOf(currency), (rate) => rate * 100));
```

- Atoms leave their registry with their last reader, `Atom.setIdleTTL` delays it, and `Atom.keepAlive` keeps them
- `Atom.swr` serves a held value during its refresh, and `Atom.optimisticFn` shows a write until its effect ends
- `Atom.kvs` stores a value by schema in a `KeyValueStore`, and `Atom.searchParam` in the page address
- `Atom.batch` joins writes into one notification
- `Atom.toStream` and `Atom.getResult` read an atom from an effect that holds an `AtomRegistry`
- `Atom.initialValue` pairs in `initialValues` of `AtomRegistry.layerOptions` give a server render its values, as `effect/ui` never reads `Atom.withServerValue`
- `Atom.serializable` names an atom `Hydration.dehydrate` transfers

## [03]-[UI_ATOM_BRIDGE_AND_SSR]

`UiAtom` shares an atom as a provider, so components read it through `reads` and write it through a command:

```ts
import { Schema } from 'effect';
import { Atom } from 'effect/reactivity';
import { UiAtom, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';

const Filter = Schema.Literals(['all', 'open', 'done']);

const filterAtom = Atom.make(Filter.make('all')).pipe(Atom.keepAlive);

const SharedFilter = UiAtom.share(filterAtom, { name: 'items/Filter', schema: Filter });

const FilterMessage = UiSchema.TaggedEnum({ Picked: { filter: Filter } });

const FilterBar = Html.component({
    name: 'FilterBar',
    model: Schema.Null,
    message: FilterMessage,
    reads: { current: SharedFilter },
}).make({
    init: () => null,
    update: { Picked: ($, { filter }) => $.run(SharedFilter.set(filter)) },
    view: (h) =>
        h.div(
            Filter.literals.map((filter) =>
                h.button
                    .key(filter)
                    .attr('aria-pressed', `${filter === h.reads.current}`)
                    .on('click', FilterMessage.Picked({ filter }))
                    .children(filter),
            ),
        ),
});
```

- Programs provide one `AtomRegistry.layer` above every reader, and a subtree with a registry of its own holds separate values
- `UiAtom.family` shares an atom per argument, and a reader picks its argument with `select`
- `HtmlServer.renderToHtml` encodes models and queries, so atoms cross through `Hydration` or root props
