import { OpenTui } from '@effect/ui-opentui';
import { ColorScheme } from '@rasm/color/scheme';
import { Effect, flow, Match, Option, pipe, Schema, Struct } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Command, Component, UiSchema } from 'effect/ui';
import { KeyMap } from '#/keymap';
import { Overlay } from '#/overlay';
import { List } from '#/widgets/list';

// --- [MODELS] --------------------------------------------------------------------------

class Entry extends Schema.Opaque<Entry>()(Schema.Struct({ id: Schema.String, title: Schema.String, category: Schema.optionalKey(Schema.String), keys: Schema.optionalKey(Schema.String), disabled: Schema.optionalKey(Schema.Boolean) })) {}

class Palette extends Schema.Opaque<Palette>()(Schema.Struct({ commands: Schema.Array(Entry), title: Schema.optionalKey(Schema.String), placeholder: Schema.optionalKey(Schema.String), empty: Schema.optionalKey(Schema.String) })) {}

const Event = UiSchema.TaggedEnum({ Executed: { id: Entry.fields.id }, Dismissed: {} });

const Opened = Schema.TaggedStruct('Opened', {});

// --- [SERVICES] ------------------------------------------------------------------------

class Open extends Command.Service<Open>()('@rasm/tui/CommandPalette/Open', { args: Palette.fields, success: Event }) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const Picker = OpenTui.component({
    name: 'CommandPicker',
    props: Schema.Struct({ items: Schema.Array(List.Item), ground: ColorScheme.Ground, ...Struct.pick(Palette.fields, ['placeholder', 'empty']) }),
    model: Schema.Null,
    message: Event,
    events: Event,
}).make({
    init: () => null,
    update: ($, event) => $.emit(event),
    subscriptions: () => [KeyMap.subscribe([{ on: 'dismiss', message: Event.Dismissed() }])],
    view: (h) =>
        List(h, {
            props: { items: AsyncResult.success(h.props.items), filter: Struct.pick(h.props, ['placeholder']), ...Struct.pick(h.props, ['ground', 'empty']) },
            onEmit: List.Event.match({ Activated: ({ item }) => Event.Executed({ id: item.id }), Highlighted: () => undefined, Marked: () => undefined }),
        }),
});

const open = Effect.fnUntraced(function* (palette: Palette) {
    const overlay = yield* Overlay;
    const keymap = yield* KeyMap;
    const items = palette.commands.map((entry) => ({
        id: entry.id,
        label: pipe(entry.category, Option.fromUndefinedOr, Option.match({ onNone: () => entry.title, onSome: (category) => `${category}: ${entry.title}` })),
        ...pipe(
            entry.keys,
            Option.fromUndefinedOr,
            Option.map((keys) => ({ detail: keymap.display(keys) })),
            Option.getOrUndefined,
        ),
        ...Struct.pick(entry, ['disabled']),
    }));
    return yield* overlay.open({
        kind: Overlay.Kind.cases.Modal.make({}),
        placement: Overlay.Placement.cases.Edge.make({ side: 'top', align: 'center' }),
        frame: { title: palette.title },
        result: Schema.Option(Schema.String),
        content: Picker,
        props: ({ ground }) => ({ items, ground, ...Struct.pick(palette, ['placeholder', 'empty']) }),
        settle: Event.match({ Executed: ({ id }) => Option.some(Option.some(id)), Dismissed: () => Option.some(Option.none()) }),
    });
});

const CommandPalette = Object.assign(
    Component.provide(
        Component.define({ name: 'CommandPalette', props: Schema.Struct({ ...Palette.fields, trigger: Schema.String }), model: Schema.Null, message: Schema.Union([Opened, Event]), events: Event }).logic({
            init: () => null,
            update: ($, message) =>
                Match.value(message).pipe(
                    Match.tag('Opened', () => $.run(Open.make(Struct.omit($.props, ['trigger'])))),
                    Match.orElse((event) => $.emit(event)),
                ),
            subscriptions: ({ props }) => [
                KeyMap.subscribe([
                    { on: { chord: props.trigger }, message: Opened.make({}), desc: props.title },
                    ...props.commands.flatMap(({ id, title, keys, disabled }) =>
                        pipe(
                            keys,
                            Option.fromUndefinedOr,
                            Option.filter(() => disabled !== true),
                            Option.map((chord) => ({ on: { chord }, message: Event.Executed({ id }), desc: title })),
                            Option.toArray,
                        ),
                    ),
                ]),
            ],
        }),
        Open.toLayer(Effect.context<Overlay | KeyMap>().pipe(Effect.map((context) => flow(open, Effect.map(Option.match({ onNone: () => Event.Dismissed(), onSome: (id) => Event.Executed({ id }) })), Effect.provideContext(context))))),
    ),
    { Command: Entry, Event, open },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { CommandPalette };
