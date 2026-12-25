import { Effect, Option, Schema, Struct } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Command, Component, UiSchema } from 'effect/ui';
import { TuiKeymap } from '#/keymap';
import { TuiOverlay } from '#/overlay';
import { List } from '#/widgets/list';

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct(Struct.Record(['title', 'placeholder', 'empty'], Schema.optional(Schema.String)));

const Event = UiSchema.TaggedEnum({ Executed: { id: TuiKeymap.Command.fields.id }, Dismissed: {} });

const Opened = Schema.TaggedStruct('Opened', {});

// --- [OPERATIONS] ----------------------------------------------------------------------

const open = Effect.fnUntraced(function* ({ title, placeholder, empty }: typeof Options.Type) {
    const keymap = yield* TuiKeymap;
    const items = keymap.commands().map(({ id, title: name, group, keys, enabled }) => ({ id, label: group === undefined ? name : `${group}: ${name}`, detail: keys, disabled: !enabled }));
    const picked = yield* List.open({ title, empty, filter: { placeholder }, items: AsyncResult.success(items), placement: TuiOverlay.Placement.cases.Aligned.make({ vertical: 'start' }) });
    return yield* Effect.sync(() => picked.pipe(Option.map(Struct.get('id')), Option.filter(keymap.run)));
});

const openPalette = Command.make('@rasm/tui/CommandPalette', { args: Options }, (options) => Effect.map(open(options), Option.match({ onNone: () => Event.Dismissed(), onSome: (id) => Event.Executed({ id }) })));

const TuiCommandPalette = Object.assign(
    Component.define({ name: 'CommandPalette', props: Schema.Struct({ ...Options.fields, trigger: Schema.String }), model: Schema.Null, message: Schema.Union([Opened, Event]), events: Event }).logic({
        init: () => null,
        update: ($, message) => (message._tag === 'Opened' ? $.run(openPalette.make(Struct.omit($.props, ['trigger']))) : $.emit(message)),
        subscriptions: ({ props }) => [TuiKeymap.subscribe([{ on: { key: props.trigger }, message: Opened.make({}), title: props.title }])],
    }),
    { Event, open },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiCommandPalette };
