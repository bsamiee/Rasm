import { LayoutTransition } from '@rasm/web-motion/layout-transition';
import { Presence } from '@rasm/web-motion/presence';
import { Array, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Room = Schema.Struct({ id: Schema.String, title: Schema.String });

const Message = UiSchema.TaggedEnum({ Closed: { id: Schema.String }, Opened: {}, Settled: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const rooms = ['Entrance hall', 'Reading room', 'Courtyard', 'Archive', 'Workshop'].map((title) => ({ id: title, title }));

const Rooms = Presence.of({ item: Room, key: ({ id }) => id });

const Directory = Html.component({
    name: 'Directory',
    props: Schema.Struct({ enter: Presence.Offset, exit: Presence.Offset, stagger: Schema.optionalKey(Schema.Boolean), wait: Schema.optionalKey(Schema.Boolean), appear: Schema.optionalKey(Schema.Boolean), collapse: Schema.optionalKey(Schema.Boolean) }),
    model: Schema.Struct({ open: Schema.Array(Room), settled: Schema.Int }),
    message: Message,
}).make({
    init: () => ({ open: Array.take(rooms, 3), settled: 0 }),
    update: {
        Closed: ($, { id }) => $.evolve({ open: $.model.open.filter((room) => room.id !== id) }),
        Opened: ($) => {
            const held = new Set($.model.open.map(({ id }) => id));
            return $.evolve({ open: rooms.filter((room, at) => held.has(room.id) || at === rooms.findIndex(({ id }) => !held.has(id))) });
        },
        Settled: ($) => $.evolve({ settled: (count) => count + 1 }),
    },
    view: (h, { open, settled }) => {
        const { enter, exit, stagger = false, collapse = false, ...options } = h.props;
        return h.div(
            h.button.on('click', Message.Opened()).children('Open a room'),
            Rooms(h, {
                props: { items: open, ...options },
                onEmit: { Settled: () => Message.Settled() },
                view: (presence) =>
                    h.ul
                        .style({ position: 'relative', ...Presence.style({ enter, exit }), ...(stagger && { '--stagger-interval': 'var(--motion-stagger)' }) })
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
    fade: { props: { enter: {}, exit: {} } },
    slide: { props: { enter: { x: '-2rem' }, exit: { x: '2rem' } } },
    grow: { props: { enter: { scale: 0.8, filter: 'blur(6px)' }, exit: { scale: 1.1 } } },
    appear: { props: { enter: { y: '1rem' }, exit: {}, appear: true, stagger: true } },
    collapse: { props: { enter: {}, exit: {}, collapse: true } },
    wait: { props: { enter: { y: '1rem' }, exit: { y: '-1rem' }, wait: true } },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { PresenceCases };
