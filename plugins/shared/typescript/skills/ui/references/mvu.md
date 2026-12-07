# [UI_MVU]

`effect/ui` modules covering components, commands, subscriptions, shared state, queries, routing, validation, and virtualization.

## [01]-[MODULES]

| [INDEX] | [GROUP]        | [MODULES]                                                           |
| :-----: | :------------- | :------------------------------------------------------------------ |
|  [01]   | Core MVU       | `Component`, `View`, `Command`, `Subscription`, `Mount`, `Renderer` |
|  [02]   | Architecture   | `Feature`, `Head`, `MessageLog`, `UiAtom`                           |
|  [03]   | Data and wire  | `Query`, `QueryPersistence`, `UiHttpApi`, `UiRpc`                   |
|  [04]   | Navigation     | `Route`, `Router`, `RouterStack`                                    |
|  [05]   | Forms and list | `UiSchema`, `UiStruct`, `Validation`, `Virtualizer`                 |

## [02]-[COMPONENTS_COMMANDS_AND_SHARED_STATE]

- Define tagged message and event unions with `UiSchema.TaggedEnum`, and build components with `Component.define` or host-typed `Html.component`
- Update plain-struct models with `UiStruct.evolve`; avoid `UiStruct.evolve` on `Schema.Class` models (drops prototypes) and use `$.set` instead
- Keep `init`, `update`, and `view` pure; declare side effects via `Command.Service` or `Command.make` and event streams via `Subscription`
- Declare child instances directly inside views by calling `Child(h, { key, props })`
- Convert silent commands with `Command.asNoop` (or return `Component.noop`) instead of dummy message variants, and test with `Component.isNoop`
- React to prop updates via `onPropsChange(props, previous)` returning `Msg | undefined`; resulting `update` commands defer until reconcile ends
- Chains exceeding 100 `onPropsChange` messages or 100 `$.send` rounds throw to stop infinite loops
- Share state downward with headless providers declaring `shares` (and optional `Component.sharedKey` for decoupled reader imports)
- Read shared state via `reads` and message providers upward with `$.send(Provider, message)`, tracked statically in `R` via `Component.Shared<Name>`
- Group domain commands, queries, and subscriptions into a `Feature.Service` capability to isolate components from transport clients
- Call `Renderer.onFlush({ before, after })` inside `Mount.make` (`before` pre-commit, `after` post-commit, scoped); calls outside a tree no-op
- Inspect causal event trails via `MessageLog` (`noop`, `makeEncoded`, `fanout`, `socket`)

```ts
import { Boolean, Schema } from 'effect';
import { Command, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';

class Item extends Schema.Class<Item, { readonly brand: unique symbol }>('Item')({
    id: Schema.String,
    title: Schema.String,
    done: Schema.Boolean,
}) {}

const ItemMessage = UiSchema.TaggedEnum({ Toggle: {}, Save: {} });
const ItemEvent = UiSchema.TaggedEnum({ Toggled: { done: Schema.Boolean } });

class SaveItem extends Command.Service<SaveItem>()('items/SaveItem', {
    args: { item: Item },
    success: Schema.Void,
}) {}

const ItemRow = Html.component({
    name: 'ItemRow',
    props: Schema.Struct({ item: Item }),
    model: Schema.Struct({}),
    message: ItemMessage,
    events: ItemEvent,
}).make({
    init: ($) => $.set({}),
    update: ($, message) =>
        ItemMessage.match(message, {
            Toggle: () => $.emit(ItemEvent.Toggled({ done: !$.props.item.done })),
            Save: () => $.run(SaveItem.make({ item: $.props.item }).pipe(Command.asNoop)),
        }),
    view: (h) =>
        h.li(
            h.button.on('click', ItemMessage.Toggle()).children(Boolean.match(h.props.item.done, { onTrue: () => '[x]', onFalse: () => '[ ]' })),
            h.span(h.props.item.title),
            h.button.on('click', ItemMessage.Save()).children('save'),
        ),
});

export { ItemRow };
```

## [03]-[QUERIES_ROUTING_VALIDATION_AND_VIRTUALIZATION]

- Model cached remote reads with `Query` (including infinite lists and `QueryPersistence` storage)
- Bind HTTP endpoints via `UiHttpApi` (`QueryService`, `CommandService`, `schemas`); `Supported` rejects `StreamSchema`, `Upgrade`, and `WithHeaders`
- `UiHttpApi` wraps `HttpApiClientError` automatically for supported endpoints
- Bind RPC via `UiRpc`: `QueryService` and `CommandService` use `NonStreamingTag`, `StreamService` uses `StreamingTag`, `schemas`/`wrap*` map errors
- Define typed URLs with `Route` and `Router` (`Router.props`, `Router.static`, `Router.subscription`)
- Manage multi-screen history stacks with `RouterStack` (`Entry`, `Stack`, `Navigation`, `layer`, `props`, `subscription`, `follow`, `Screens`)
- Run schema-backed form checks with `Validation`, window large lists with `Virtualizer`, and bind DOM observers through `Mount`
