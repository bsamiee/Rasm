import { DragDrop } from '@rasm/web-interaction/drag/drop';
import { DragPlacement } from '@rasm/web-interaction/drag/placement';
import { Option, Record, Schema, Struct } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { SplitTree } from '#/panes/split-tree';

// --- [VALUES] --------------------------------------------------------------------------

const sides = { center: 'center', top: 'top', bottom: 'bottom', 'inline-start': 'start', 'inline-end': 'end' } as const;

const containerTags = ['div', 'nav', 'section'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Destination = Schema.TaggedUnion({ Strip: { pane: Schema.String, before: Schema.NullOr(Schema.String) }, Pane: { pane: Schema.String, side: Schema.Union([SplitTree.Side, Schema.Literal('center')]) } });

const Props = Schema.Struct({ panes: Schema.Record(Schema.String, Schema.Struct({ tabs: Schema.Array(Schema.String), sides: Schema.Array(SplitTree.Side) })), accept: Schema.Array(Schema.String) });

const Message = UiSchema.TaggedEnum({ Lifted: { ids: Schema.Array(Schema.String) }, Targeted: { destination: Schema.NullOr(Destination) }, Dropped: { ids: Schema.Array(Schema.String), isTab: Schema.Boolean, destination: Destination }, Ended: {} });

const Events = UiSchema.TaggedEnum({ Dropped: { ids: Schema.Array(Schema.String), isTab: Schema.Boolean, destination: Destination } });

const idle = { ids: [], destination: null };

// --- [COMPONENT] -----------------------------------------------------------------------

const TabDrag = Object.assign(
    Html.component({ name: 'TabDrag', props: Props, model: Schema.Struct({ ids: Schema.Array(Schema.String), destination: Schema.NullOr(Destination) }), message: Message, events: Events }).make({
        init: () => idle,
        update: { Lifted: ($, { ids }) => $.evolve({ ids }), Targeted: ($, { destination }) => $.evolve({ destination }), Dropped: ($, drop) => $.set(idle).emit(Events.Dropped(Struct.omit(drop, ['_tag']))), Ended: ($) => $.set(idle) },
        parts: (p, { ids, destination }) => {
            const { panes, accept } = p.props;
            const type = p.id('tab');
            const getBodyId = (pane: string) => p.id('body', pane);
            const zones = Record.fromEntries(
                Record.toEntries(panes).flatMap(([pane, { tabs, sides: openSides }]) => [
                    [pane, { accept: [type, ...accept] }],
                    [getBodyId(pane), { accept: [type, ...accept], sides: Struct.keys(sides).filter((side) => side === 'center' || (openSides.some((name) => name === sides[side]) && !(ids.length > 0 && tabs.every((tab) => ids.includes(tab))))) }],
                ]),
            );
            const toDestination = DragPlacement.Place.match({
                Between: ({ list, before }) => Destination.cases.Strip.make({ pane: list, before }),
                On: ({ id, side }) => Destination.cases.Pane.make({ pane: Record.keys(panes).find((pane) => getBodyId(pane) === id) ?? id, side: sides[side] }),
                At: ({ id }) => Destination.cases.Pane.make({ pane: id, side: 'center' }),
            });
            const toMessage = (event: typeof DragDrop.Event.Type) =>
                DragDrop.Event.match(event, {
                    Lifted: ({ payload }) => Message.Lifted({ ids: payload.ids }),
                    Targeted: ({ place, refusal }) => Message.Targeted({ destination: Option.isSome(refusal) ? null : Option.getOrNull(Option.map(place, toDestination)) }),
                    Rested: () => Component.noop,
                    Dropped: ({ payload, place }) => Message.Dropped({ ids: payload.ids, isTab: payload.types.includes(type), destination: toDestination(place) }),
                    Received: () => Message.Ended(),
                    Exited: () => Message.Ended(),
                    Cancelled: () => Message.Ended(),
                });
            const lists = Record.map(panes, ({ tabs }) => tabs);
            const drag = DragDrop({ lists, types: Record.fromIterableWith(Record.values(lists).flat(), (id) => [id, type]), zones });
            const strip = destination !== null && Destination.guards.Strip(destination) ? destination : undefined;
            const target = destination !== null && Destination.guards.Pane(destination) ? destination : undefined;
            return {
                root: p.part(containerTags, (b) => b.onMount(Mount.map(drag, toMessage))),
                strip: p.part(containerTags, (b, pane: string) => b.attrs({ [DragDrop.zone]: pane, 'data-drop': strip?.pane === pane && strip.before === null ? 'end' : undefined })),
                tab: p.part('button', (b, id: string) => b.attrs({ [DragDrop.item]: id, 'data-drop': strip?.before === id ? 'before' : undefined, 'data-dragged': ids.includes(id) ? '' : undefined })),
                body: p.part(containerTags, (b, pane: string) => b.attrs({ [DragDrop.zone]: getBodyId(pane), 'data-drop': target?.pane === pane ? target.side : undefined })),
            };
        },
    }),
    { Destination, Event: Events },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { TabDrag };
