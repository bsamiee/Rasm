import { Arrangement } from '@rasm/web-motion/arrangement';
import { Array, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const seat = { x: 'var(--seat)', translateLimit: 1 };

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Advanced: {} });
const Props = Schema.Struct({ arrangement: Arrangement, to: Schema.optionalKey(Arrangement), kind: Schema.Literals(['line', 'loop']), count: Schema.Int, position: Schema.Finite });

// --- [FIXTURES] ------------------------------------------------------------------------

const Deck = Html.component({ name: 'Deck', props: Props, model: Schema.Struct({ position: Schema.Finite }), message: Message }).make({
    init: ({ props: { position } }) => ({ position }),
    update: { Advanced: ($) => $.evolve({ position: $.model.position + 1 }) },
    view: (h, { position }) =>
        h.div.style({ display: 'grid', placeItems: 'center', gap: '24px', inlineSize: '800px', blockSize: '600px', overflow: 'clip' }).children(
            h.div
                .attrs({ 'data-arrangement': h.props.kind, role: 'group', 'aria-label': 'Deck' })
                .style({ inlineSize: '100px', blockSize: '60px', '--arrangement-position': `${position}`, transition: '--arrangement-position var(--motion-spatial)' })
                .children(
                    Array.makeBy(h.props.count, (index) =>
                        h.div.attrs({ role: 'img', 'aria-label': `Card ${index}` }).style({ inlineSize: '100px', blockSize: '60px', '--seat': `${(index - 1) * 40}px`, background: 'var(--color-accent-fill, teal)', ...Arrangement.style(h.props.arrangement, h.props.to === undefined ? {} : { to: h.props.to }) }),
                    ),
                ),
            h.button.on('click', Message.Advanced()).children('Next'),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ArrangementCases = Case.make(Deck, {
    row: { props: Props.make({ kind: 'line', count: 4, position: 1.25, arrangement: { next: { x: '120%' } } }) },
    endless: { props: Props.make({ kind: 'loop', count: 6, position: 1.25, arrangement: { next: { x: '100px' } } }) },
    cube: { props: Props.make({ kind: 'line', count: 3, position: 1, arrangement: { next: { rotateY: '90deg' }, origin: { z: '-50px' } } }) },
    wheel: { props: Props.make({ kind: 'line', count: 3, position: 1, arrangement: { next: { rotateZ: '90deg' }, origin: { y: '100px' }, upright: true } }) },
    lifted: { props: Props.make({ kind: 'line', count: 4, position: 0, arrangement: { front: { y: '-22px' }, next: { y: '10px' } } }) },
    pile: { props: Props.make({ kind: 'line', count: 5, position: 2, arrangement: { next: { y: '40px' }, previous: { y: '-10px', scale: 0.5, falloff: 2 } } }) },
    limited: { props: Props.make({ kind: 'line', count: 7, position: 3, arrangement: { next: { x: '50px', rotateZ: '90deg', rotateLimit: 1, translateLimit: 2, opacity: 0.2, falloff: 2 } } }) },
    seated: { props: Props.make({ kind: 'line', count: 3, position: 1.4, arrangement: { front: { x: 'var(--seat)' }, next: seat, previous: seat }, to: { next: { y: '100px' } } }) },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ArrangementCases };
