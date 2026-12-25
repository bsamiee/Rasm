import { Drag } from '@rasm/web-motion/gestures/drag';
import { Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Reported: { event: Drag.Event }, Returned: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const Card = Html.component({ name: 'Card', props: Drag.Options, model: Schema.Struct({ offset: Schema.Struct({ x: Schema.Finite, y: Schema.Finite }), heard: Schema.String }), message: Message }).make({
    init: () => ({ heard: '', offset: { x: 0, y: 0 } }),
    update: { Reported: ($, { event }) => $.set({ heard: `${$.model.heard} ${event._tag}`.trim(), offset: event._tag === 'Settled' ? event.offset : $.model.offset }), Returned: ($) => $.set({ heard: '', offset: { x: 0, y: 0 } }) },
    view: (h, { offset, heard }) =>
        h.div.children(
            h.div
                .attr('data-frame', '')
                .style({ inlineSize: '400px', blockSize: '200px', background: 'var(--color-panel, whitesmoke)' })
                .children(
                    h.div
                        .attrs({ role: 'img', 'aria-label': 'Card' })
                        .style({ inlineSize: '100px', blockSize: '60px', background: 'var(--color-accent-fill, teal)', translate: 'var(--drag-x) var(--drag-y)' })
                        .onMount(Drag({ ...h.props, offset }).pipe(Mount.map((event) => Message.Reported({ event }))))
                        .children(h.props.handle === undefined ? undefined : h.div.attr('data-handle', '').style({ blockSize: '12px', background: 'var(--color-separator-strong, slategray)' })),
                ),
            h.button.on('click', Message.Returned()).children('Return the card'),
            h.output(heard),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const DragCases = Case.make(Card, {
    handled: { props: { handle: '[data-handle]' } },
    free: { props: {} },
    framed: { props: Drag.Options.make({ bounds: { _tag: 'Within', selector: '[data-frame]' } }) },
    sliding: { props: Drag.Options.make({ axis: 'x', bounds: { _tag: 'Within', selector: '[data-frame]' }, snap: { x: { _tag: 'Edges' } } }) },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { DragCases };
