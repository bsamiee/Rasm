import { LayoutTransition } from '@rasm/web-motion/layout-transition';
import { Presence } from '@rasm/web-motion/presence';
import { Array, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const rooms = ['Entrance hall', 'Reading room', 'Courtyard', 'Archive', 'Workshop'].map((title) => ({ id: title, title }));

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Closed: { id: Schema.String }, Opened: {}, Settled: {} });

const Props = Schema.Struct({
    enter: Presence.Keyframe,
    exit: Presence.Keyframe,
    stagger: Schema.optionalKey(Schema.Literals(['first', 'last', 'center', 'edges'])),
    wait: Schema.optionalKey(Schema.Boolean),
    appear: Schema.optionalKey(Schema.Boolean),
    collapse: Schema.optionalKey(Schema.Boolean),
    rooms: Schema.optionalKey(Schema.Int),
});

const Room = Schema.Struct({ id: Schema.String, title: Schema.String });

// --- [FIXTURES] ------------------------------------------------------------------------

const Rooms = Presence.of({ item: Room, key: ({ id }) => id });

const Directory = Html.component({ name: 'Directory', props: Props, model: Schema.Struct({ open: Schema.Array(Room), settled: Schema.Int }), message: Message }).make({
    init: ({ props }) => ({ open: props.rooms === undefined ? Array.take(rooms, 3) : Array.makeBy(props.rooms, (at) => ({ id: `${at}`, title: `Room ${at}` })), settled: 0 }),
    update: {
        Closed: ($, { id }) => $.evolve({ open: $.model.open.filter((room) => room.id !== id) }),
        Opened: ($) => {
            const held = new Set($.model.open.map(({ id }) => id));
            return $.evolve({ open: rooms.filter((room, at) => held.has(room.id) || at === rooms.findIndex(({ id }) => !held.has(id))) });
        },
        Settled: ($) => $.evolve({ settled: (count) => count + 1 }),
    },
    view: (h, { open, settled }) => {
        const { enter, exit, stagger, collapse = false, wait = false, appear = false } = h.props;
        return h.div(
            h.button.on('click', Message.Opened()).children('Open a room'),
            Rooms(h, {
                props: { items: open, wait, appear },
                onEmit: { Settled: () => Message.Settled() },
                view: (presence) =>
                    h.ul
                        .style({ position: 'relative', ...Presence.style({ enter, exit }) })
                        .attr('data-stagger', stagger)
                        .onMount(LayoutTransition({ pin: collapse }))
                        .children(
                            presence.items.map((entry) =>
                                presence.item(h.li.key(entry.key).attr('data-collapse', collapse ? '' : undefined), entry).children(
                                    entry.item.title,
                                    h.button
                                        .attr('aria-label', `Close ${entry.item.title}`)
                                        .on('click', Message.Closed({ id: entry.key }))
                                        .children('Close'),
                                ),
                            ),
                        ),
            }),
            h.output(`${settled}`),
        );
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const PresenceCases = Case.make(Directory, {
    fade: { props: Props.make({ enter: {}, exit: {} }) },
    slide: { props: Props.make({ enter: { x: '-2rem' }, exit: { x: '2rem' } }) },
    grow: { props: Props.make({ enter: { scale: 0.8, filter: 'blur(6px)' }, exit: { scale: 1.1 } }) },
    appear: { props: Props.make({ enter: { y: '1rem' }, exit: {}, appear: true, stagger: 'first' }) },
    collapse: { props: Props.make({ enter: {}, exit: {}, collapse: true }) },
    long: { props: Props.make({ enter: { y: '1rem' }, exit: {}, appear: true, stagger: 'first', rooms: 40 }) },
    fromLast: { props: Props.make({ enter: {}, exit: {}, appear: true, stagger: 'last', rooms: 5 }) },
    fromCenter: { props: Props.make({ enter: {}, exit: {}, appear: true, stagger: 'center', rooms: 5 }) },
    fromEdges: { props: Props.make({ enter: {}, exit: {}, appear: true, stagger: 'edges', rooms: 5 }) },
    wait: { props: Props.make({ enter: { y: '1rem' }, exit: { y: '-1rem' }, wait: true }) },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { PresenceCases };
