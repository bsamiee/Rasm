import { Array, Effect, flow, Match, Option, pipe, Schema, Struct, UndefinedOr } from 'effect';
import { Command, Component, UiSchema } from 'effect/ui';
import { KeyMap } from '#/keymap';
import { Overlay } from '#/overlay';
import { Dialog } from '#/overlay/dialog';

// --- [MODELS] --------------------------------------------------------------------------

class Palette extends Schema.Opaque<Palette>()(Schema.Struct({ title: Schema.optionalKey(Schema.String), placeholder: Schema.optionalKey(Schema.String), empty: Schema.optionalKey(Schema.String) })) {}

const Event = UiSchema.TaggedEnum({ Executed: { id: KeyMap.Command.fields.id }, Dismissed: {} });

const Opened = Schema.TaggedStruct('Opened', {});

// --- [SERVICES] ------------------------------------------------------------------------

class Open extends Command.Service<Open>()('@rasm/tui/CommandPalette/Open', { args: Palette.fields, success: Event }) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const open = Effect.fnUntraced(function* (palette: Palette) {
    const keymap = yield* KeyMap;
    const items = keymap.commands().map(({ id, title, category, keys, enabled }) => ({
        id,
        label: pipe(category, UndefinedOr.match({ onUndefined: () => title, onDefined: (group) => `${group}: ${title}` })),
        disabled: !enabled,
        ...pipe(
            keys,
            Option.fromUndefinedOr,
            Option.map((detail) => ({ detail })),
            Option.getOrUndefined,
        ),
    }));
    const picked = Array.isReadonlyArrayNonEmpty(items) ? yield* Dialog.Choose.open({ ...Struct.pick(palette, ['title', 'empty']), items, filter: Struct.pick(palette, ['placeholder']), placement: Overlay.Placement.cases.Edge.make({ side: 'top', align: 'center' }) }) : Option.none();
    return yield* Effect.sync(() => picked.pipe(Option.map(Struct.get('id')), Option.filter(keymap.run)));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const CommandPalette = Object.assign(
    Component.provide(
        Component.define({ name: 'CommandPalette', props: Schema.Struct({ ...Palette.fields, trigger: Schema.String }), model: Schema.Null, message: Schema.Union([Opened, Event]), events: Event }).logic({
            init: () => null,
            update: ($, message) =>
                Match.value(message).pipe(
                    Match.tag('Opened', () => $.run(Open.make(Struct.omit($.props, ['trigger'])))),
                    Match.orElse((event) => $.emit(event)),
                ),
            subscriptions: ({ props }) => [KeyMap.subscribe([{ on: { chord: props.trigger }, message: Opened.make({}), desc: props.title }])],
        }),
        Open.toLayer(Effect.context<Overlay | KeyMap>().pipe(Effect.map((context) => flow(open, Effect.map(Option.match({ onNone: () => Event.Dismissed(), onSome: (id) => Event.Executed({ id }) })), Effect.provideContext(context))))),
    ),
    { Event, open },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { CommandPalette };
