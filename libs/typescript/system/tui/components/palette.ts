import { OpenTui } from '@effect/ui-opentui';
import { Match, Option, Schema } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { UiSchema } from 'effect/ui';
import { Dialog } from '#/components/dialog';
import { List } from '#/components/list';
import { KeyMap } from '#/keymap';
import { Theme } from '#/theme';

// --- [MODELS] --------------------------------------------------------------------------

class Command extends Schema.Opaque<Command>()(Schema.Struct({ id: Schema.String, title: Schema.String, category: Schema.optionalKey(Schema.String), keys: Schema.optionalKey(Schema.String), disabled: Schema.optionalKey(Schema.Boolean) })) {}

const Message = UiSchema.TaggedEnum({ Opened: {}, Closed: {}, Executed: { id: Schema.String } });

const Event = UiSchema.TaggedEnum({ Executed: { id: Schema.String }, Dismissed: {} });

// --- [COMPOSITION] ---------------------------------------------------------------------

const component = OpenTui.component({
    name: 'CommandPalette',
    props: Schema.Struct({
        commands: Schema.Array(Command),
        trigger: Schema.optionalKey(Schema.String),
        open: Schema.optionalKey(Schema.Boolean),
        title: Schema.optionalKey(Schema.String),
        placeholder: Schema.optionalKey(Schema.String),
        width: Schema.optionalKey(Schema.Union([Schema.Int, Schema.TemplateLiteral([Schema.Finite, '%'])])),
    }),
    model: Schema.Struct({ open: Schema.Boolean }),
    message: Message,
    events: Event,
    reads: { theme: Theme.shared },
}).make({
    init: ($) => ({ open: $.props.open === true }),
    onPropsChange: ({ open = false }, previous) =>
        Match.value({ open, changed: open !== (previous.open ?? false) }).pipe(
            Match.when({ open: true, changed: true }, () => Message.Opened()),
            Match.when({ open: false, changed: true }, () => Message.Closed()),
            Match.orElse(() => undefined),
        ),
    update: ($, message) =>
        Message.match(message, {
            Opened: () => ({ open: true }),
            Closed: () => $.set({ open: false }).emit(Event.Dismissed()),
            Executed: ({ id }) => $.set({ open: false }).emit(Event.Executed({ id })),
        }),
    subscriptions: ({ model, props }) => [
        KeyMap.subscribe([
            ...Option.fromUndefinedOr(props.trigger).pipe(
                Option.map((key) => ({ key, message: Message.Opened(), whileTyping: true })),
                Option.toArray,
            ),
            ...props.commands.flatMap(({ id, title, keys, disabled }) => (keys === undefined || disabled === true ? [] : [{ key: keys, message: Message.Executed({ id }), desc: title }])),
        ]),
        model.open && KeyMap.subscribe([{ key: 'escape', message: Message.Closed(), whileTyping: true }], 1),
    ],
    view: (h, model) =>
        model.open
            ? Dialog(h, {
                  theme: h.reads.theme,
                  title: h.props.title,
                  width: h.props.width,
                  content: List(h, {
                      props: {
                          items: AsyncResult.success(
                              h.props.commands.map(({ id, title, category, keys, disabled }) => List.Item.make({ id, label: title, ...Option.fromUndefinedOr(keys ?? category).pipe(Option.match({ onNone: () => ({}), onSome: (detail) => ({ detail }) })), ...(disabled === undefined ? {} : { disabled }) })),
                          ),
                          filter: h.props.placeholder === undefined ? {} : { placeholder: h.props.placeholder },
                          focused: true,
                      },
                      onEmit: List.Event.match({ Activated: ({ item }) => Message.Executed({ id: item.id }), Highlighted: () => undefined, Marked: () => undefined }),
                  }),
              })
            : h.box.visible(false),
});

const CommandPalette = Object.assign(component, { Command, Event });

// --- [EXPORTS] -------------------------------------------------------------------------

export { CommandPalette };
