import { Drag } from '@rasm/web-motion/gestures/drag';
import { Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const PICTURE = `data:image/svg+xml,${encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="100" height="48"><rect width="100" height="48" fill="teal"/></svg>')}`;

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Reported: { event: Drag.Event }, Returned: {}, Lifted: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const Card = Html.component({ name: 'Card', props: Drag.Args, model: Schema.Struct({ offset: Schema.Struct({ x: Schema.Finite, y: Schema.Finite }), reports: Schema.String }), message: Message }).make({
    init: () => ({ reports: '', offset: { x: 0, y: 0 } }),
    update: { Reported: ($, { event }) => $.set({ reports: `${$.model.reports} ${event._tag}`.trim(), offset: event._tag === 'Settled' ? event.offset : $.model.offset }), Returned: ($) => $.set({ reports: '', offset: { x: 0, y: 0 } }), Lifted: ($) => $.evolve({ offset: { x: 0, y: 80 } }) },
    view: (h, { offset, reports }) =>
        h.div.children(
            h.div
                .attr('data-frame', '')
                .style({ inlineSize: '400px', blockSize: '200px', background: 'var(--color-panel, whitesmoke)' })
                .children(
                    h.div
                        .attrs({ role: 'group', 'aria-label': 'Card' })
                        .style({ inlineSize: '100px', blockSize: '60px', background: 'var(--color-accent-fill, teal)', translate: 'var(--drag-x) var(--drag-y)' })
                        .onMount(Drag({ ...h.props, offset }).pipe(Mount.map((event) => Message.Reported({ event }))))
                        .children(
                            h.props.handle === undefined ? undefined : h.div.attr('data-handle', '').style({ blockSize: '12px', background: 'var(--color-separator-strong, slategray)' }),
                            h.a.attrs({ href: '#opened' }).children(h.img.attrs({ src: PICTURE, alt: 'Plan' }).style({ display: 'block', inlineSize: '100px', blockSize: '48px' })),
                        ),
                ),
            h.button.on('click', Message.Returned()).children('Return the card'),
            h.button.on('click', Message.Lifted()).children('Lower the card'),
            h.output(reports),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const DragCases = Case.make(Card, {
    handled: { props: { handle: '[data-handle]' } },
    free: { props: {} },
    framed: { props: Drag.Args.make({ bounds: { _tag: 'Within', selector: '[data-frame]' } }) },
    sliding: { props: Drag.Args.make({ axis: 'x', bounds: { _tag: 'Within', selector: '[data-frame]' }, snap: { x: { _tag: 'Edges' } } }) },
    slotted: {
        props: Drag.Args.make({
            snap: {
                points: [
                    { x: 0, y: 0 },
                    { x: 200, y: 30 },
                    { x: 60, y: 120 },
                ],
            },
        }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { DragCases };
