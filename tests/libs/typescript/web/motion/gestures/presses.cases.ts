import { Presses } from '@rasm/web-motion/gestures/presses';
import { Duration, Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Pad = Html.component({ name: 'Pad', props: Presses.Options, model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        h.div
            .attrs({ role: 'group', 'aria-label': 'Pad', 'data-press': '' })
            .style({ display: 'grid', placeItems: 'end', inlineSize: '400px', blockSize: '200px', background: 'color-mix(in oklab, white calc(var(--press) * 60%), var(--color-accent-fill, teal))' })
            .onMount(Presses(h.props))
            .children(h.button.style({ inlineSize: '100px', blockSize: '50px' }).children('Save')),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const PressesCases = Case.make(Pad, { lasting: { props: {} }, brief: { props: { lifetime: Duration.millis(200) } }, pair: { props: { most: 2 } } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { PressesCases };
