import { PointerPosition } from '@rasm/web-motion/gestures/pointer-position';
import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Tile = Html.component({ name: 'Tile', props: PointerPosition.Args, model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        h.div
            .attr('data-area', '')
            .style({ display: 'grid', placeItems: 'center', inlineSize: '400px', blockSize: '300px' })
            .children(
                h.div
                    .attrs({ role: 'img', 'aria-label': 'Tile', tabindex: '0' })
                    .style({ inlineSize: '200px', blockSize: '100px', perspective: '600px' })
                    .onMount(PointerPosition(h.props))
                    .children(
                        h.div.style({
                            inlineSize: '100%',
                            blockSize: '100%',
                            background: 'radial-gradient(circle at calc(50% + var(--pointer-x) * 50%) calc(50% + var(--pointer-y) * 50%), color-mix(in oklab, white calc(var(--pointer-presence) * 60%), var(--color-accent-fill, teal)), var(--color-accent-fill, teal))',
                            transform: 'rotateX(calc(var(--pointer-y) * var(--pointer-presence) * -12deg)) rotateY(calc(var(--pointer-x) * var(--pointer-presence) * 12deg)) scale(calc(1 + var(--pointer-proximity) * 0.1))',
                        }),
                    ),
            ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const PointerPositionCases = Case.make(Tile, { own: { props: {} }, within: { props: { area: '[data-area]', range: 100 } }, wandering: { props: { wander: {} } } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { PointerPositionCases };
