# [UI_MVU]

Components hold a model, change it through messages, and describe effects as values.

## [01]-[MODULES]

`effect/ui` groups its modules by concern:

| [INDEX] | [GROUP]      | [MODULES]                                                           |
| :-----: | :----------- | :------------------------------------------------------------------ |
|  [01]   | Core         | `Component`, `View`, `Command`, `Subscription`, `Mount`, `Renderer` |
|  [02]   | Architecture | `Feature`, `Head`, `MessageLog`, `UiAtom`                           |
|  [03]   | Data         | `Query`, `QueryPersistence`, `UiHttpApi`, `UiRpc`                   |
|  [04]   | Navigation   | `Route`, `Router`, `RouterStack`                                    |
|  [05]   | Forms, lists | `UiSchema`, `UiStruct`, `Validation`, `Virtualizer`                 |

## [02]-[COMPONENTS_COMMANDS_AND_SHARED_STATE]

Messages name what happened, `update` maps each to the next model or an effect, and events report to a parent:

```ts
import { Boolean, Schema } from 'effect';
import { Command, UiSchema, UiStruct } from 'effect/ui';
import { Html } from 'effect/ui/html';

const Item = Schema.Struct({ id: Schema.String, title: Schema.String, done: Schema.Boolean });

const RowMessage = UiSchema.TaggedEnum({ Pressed: {}, Dismissed: {} });
const RowEvent = UiSchema.TaggedEnum({ Changed: { item: Item } });

class RemoveItem extends Command.Service<RemoveItem>()('items/RemoveItem', { args: { id: Schema.String } }) {}

const ItemRow = Html.component({
    name: 'ItemRow',
    props: Schema.Struct({ item: Item }),
    model: Schema.Null,
    message: RowMessage,
    events: RowEvent,
}).make({
    init: () => null,
    update: {
        Pressed: ($) => $.emit(RowEvent.Changed({ item: UiStruct.evolve($.props.item, { done: Boolean.not }) })),
        Dismissed: ($) => $.run(RemoveItem.make({ id: $.props.item.id })),
    },
    view: (h) =>
        h.li(
            h.button.attr('aria-pressed', `${h.props.item.done}`).on('click', RowMessage.Pressed()).children(h.props.item.title),
            h.button.on('click', RowMessage.Dismissed()).children('Remove'),
        ),
});
```

- `$.evolve` and `UiStruct.evolve` copy plain structs, so models and props are `Schema.Struct`
- `Command.Service` without `success` runs silently, and one with it returns a message or a result `Command.match` maps
- Commands end with the instance that issued them, so a save outliving its page is issued by the layout
- `mode` (`queue`, `switch`) and `group` order runs of one command, and `h.isRunning(Command)` shows a run in progress
- `Subscription.make(name, deps, stream)` restarts its stream when `deps` change
- `Mount.make` attaches behavior to a host element, and `Renderer.onFlush` inside it reads layout before or after a commit
- `onPropsChange(props, previous)` returns a message when a prop replaces part of the model
- Headless components declaring `shares` provide a value to their subtree, read through `reads` and messaged with `$.send`
- `Component.sharedKey` names a provider in a module of its own, so readers load without it
- `Feature.Service` names a child by its props and events, and a layer supplies its component
- `MessageLog.fanout` copies a log to each sink, `MessageLog.socket` among them for a remote one

## [03]-[QUERIES_ROUTING_VALIDATION_AND_VIRTUALIZATION]

Queries share one cached entry per arguments, and a command declares what it does to them:

```ts
import { Record, Schema } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Command, Query, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';

class ListItems extends Query.Service<ListItems>()('items/ListItems', {
    success: Schema.Record(Schema.String, Item),
    staleTime: '1 minute',
}) {}

class SaveItem extends Command.Service<SaveItem>()('items/SaveItem', {
    args: { item: Item },
    optimistic: ({ item }) => [ListItems.patch({}, Record.set(item.id, item))],
    invalidates: () => [ListItems],
}) {}

const PageMessage = UiSchema.TaggedEnum({ Changed: { item: Item } });

const ItemsPage = Html.component({
    name: 'ItemsPage',
    model: Schema.Null,
    message: PageMessage,
    queries: { items: { query: ListItems, args: () => ({}) } },
}).make({
    init: () => null,
    update: { Changed: ($, { item }) => $.run(SaveItem.make({ item })) },
    view: (h) =>
        AsyncResult.match(h.queries.items, {
            onInitial: () => h.p('Loading'),
            onFailure: () => h.p('Unavailable'),
            onSuccess: ({ value }) =>
                h.ul(
                    Record.values(value).map((item) =>
                        ItemRow(h, { key: item.id, props: { item }, onEmit: { Changed: ({ item }) => PageMessage.Changed({ item }) } }),
                    ),
                ),
        }),
});
```

- `Query.InfiniteService` loads a list by page, `Query.StreamService` follows a stream, and `QueryPersistence` restores entries on reload
- `UiHttpApi` and `UiRpc` derive queries and commands from a contract, with its argument, success, and error schemas
- `UiHttpApi` covers endpoints that answer plain schemas, and streams, upgrades, and declared response headers stay with their client
- `Route.union` types every URL, `Router` navigates it, and `RouterStack` keeps screens below the current one
- `Validation.make` reports each field's failed rules from a form schema, and `Virtualizer` renders a visible window of a list
