import { Formation } from '@rasm/web-motion/formation';
import { Array, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Props = Schema.Struct({ formation: Formation, toward: Schema.optionalKey(Formation), kind: Schema.Literals(['line', 'cycle']), count: Schema.Int, position: Schema.Finite });

const Message = UiSchema.TaggedEnum({ Advanced: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const Deck = Html.component({ name: 'Deck', props: Props, model: Schema.Struct({ position: Schema.Finite }), message: Message }).make({
    init: ({ props: { position } }) => ({ position }),
    update: { Advanced: ($) => $.evolve({ position: $.model.position + 1 }) },
    view: (h, { position }) =>
        h.div.style({ display: 'grid', placeItems: 'center', gap: '24px', inlineSize: '800px', blockSize: '600px', overflow: 'clip' }).children(
            h.div
                .attrs({ 'data-formation': h.props.kind, role: 'group', 'aria-label': 'Deck' })
                .style({ inlineSize: '100px', blockSize: '60px', '--position': `${position}`, transition: '--position var(--motion-spatial)' })
                .children(
                    Array.makeBy(h.props.count, (index) =>
                        h.div.attrs({ role: 'img', 'aria-label': `Card ${index}` }).style({ inlineSize: '100px', blockSize: '60px', '--seat': `${(index - 1) * 40}px`, background: 'var(--color-accent-fill, teal)', ...Formation.style(h.props.formation, h.props.toward === undefined ? {} : { toward: h.props.toward }) }),
                    ),
                ),
            h.button.on('click', Message.Advanced()).children('Next'),
        ),
});

const seat = { x: 'var(--seat)', moveLimit: 1 };

// --- [COMPOSITION] ---------------------------------------------------------------------

const FormationCases = Case.make(Deck, {
    row: { props: Props.make({ kind: 'line', count: 4, position: 1.25, formation: { next: { x: '120%' } } }) },
    endless: { props: Props.make({ kind: 'cycle', count: 6, position: 1.25, formation: { next: { x: '100px' } } }) },
    cube: { props: Props.make({ kind: 'line', count: 3, position: 1, formation: { next: { rotateY: '90deg' }, origin: { z: '-50px' } } }) },
    wheel: { props: Props.make({ kind: 'line', count: 3, position: 1, formation: { next: { rotateZ: '90deg' }, origin: { y: '100px' }, upright: true } }) },
    lifted: { props: Props.make({ kind: 'line', count: 4, position: 0, formation: { front: { y: '-22px' }, next: { y: '10px' } } }) },
    pile: { props: Props.make({ kind: 'line', count: 5, position: 2, formation: { next: { y: '40px' }, previous: { y: '-10px', scale: 0.5, reach: 2 } } }) },
    limited: { props: Props.make({ kind: 'line', count: 7, position: 3, formation: { next: { x: '50px', rotateZ: '90deg', turnLimit: 1, moveLimit: 2, opacity: 0.2, reach: 2 } } }) },
    seated: { props: Props.make({ kind: 'line', count: 3, position: 1.4, formation: { front: { x: 'var(--seat)' }, next: seat, previous: seat }, toward: { next: { y: '100px' } } }) },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { FormationCases };
