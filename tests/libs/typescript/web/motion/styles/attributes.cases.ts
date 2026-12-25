import { Presence } from '@rasm/web-motion/presence';
import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Props = Schema.Struct({ attribute: Schema.Literals(['breathe', 'draw', 'reveal', 'scroll-progress', 'through']) });

// --- [FIXTURES] ------------------------------------------------------------------------

const Mark = Html.component({ name: 'Mark', props: Props, model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const { attribute } = h.props;
        const scrolls = attribute === 'reveal' || attribute === 'through';
        const box = h.div
            .attrs({ role: attribute === 'through' ? 'group' : 'img', 'aria-label': 'Mark', ...(scrolls ? { 'data-reveal': attribute === 'reveal' ? 'progress' : 'through' } : { [`data-${attribute}`]: '' }) })
            .style({ ...Presence.style({ enter: { opacity: 0, y: '40px' }, exit: { opacity: 0.2, y: '-20px' } }), inlineSize: '100px', blockSize: '100px', background: 'var(--color-accent-fill, teal)', ...(attribute === 'scroll-progress' && { '--scroll-source': 'nearest', position: 'sticky', insetBlockStart: '0' }) });
        return attribute === 'draw'
            ? h.svg.attrs({ viewBox: '0 0 24 24', width: '96', height: '96', fill: 'none', stroke: 'currentColor', 'stroke-width': '2', 'stroke-linecap': 'round' }).children(h.path.attrs({ role: 'img', 'aria-label': 'Mark', 'data-draw': '', pathLength: '1', d: 'M4 12 L10 18 L20 6' }))
            : h.section
                  .attrs({ tabindex: '0', 'aria-label': 'Frame' })
                  .style({ blockSize: '200px', inlineSize: '240px', overflow: 'auto' })
                  .children(h.div.style({ paddingBlock: scrolls ? '300px' : '0', blockSize: attribute === 'scroll-progress' ? '600px' : 'auto' }).children(attribute === 'through' ? box.children(h.button.children('Open')) : box));
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const AttributesCases = Case.make(Mark, {
    breathe: { props: Props.make({ attribute: 'breathe' }) },
    draw: { props: Props.make({ attribute: 'draw' }) },
    progress: { props: Props.make({ attribute: 'scroll-progress' }) },
    reveal: { props: Props.make({ attribute: 'reveal' }) },
    through: { props: Props.make({ attribute: 'through' }) },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { AttributesCases };
