import { Array, Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Props = Schema.Struct({ states: Schema.String, transition: Schema.optionalKey(Schema.String), attributes: Schema.optionalKey(Schema.Record(Schema.String, Schema.String)), stagger: Schema.optionalKey(Schema.String) });

// --- [FIXTURES] ------------------------------------------------------------------------

const Chip = Html.component({ name: 'Chip', props: Props, model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        h.div.style({ padding: '100px' }).children(
            h.button
                .attrs({ 'data-phase': h.props.states, ...h.props.attributes })
                .style({ inlineSize: '200px', blockSize: '60px', ...(h.props.transition !== undefined && { '--phase-enter': h.props.transition, '--phase-exit': h.props.transition }) })
                .children(
                    h.span
                        .attrs({ 'data-staggered-phase': '', 'data-stagger': h.props.stagger })
                        .style({ display: 'flex' })
                        .children(Array.makeBy(3, (index) => h.span.attr('data-part', `${index}`).style({ color: 'color-mix(in oklab, var(--color-accent-text, mediumblue) calc(100% * var(--staggered-phase)), var(--color-neutral-text, black))' }).children('Save'))),
                ),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const PhaseCases = Case.make(Chip, {
    hover: { props: { states: 'hover' } },
    focus: { props: { states: 'focus' } },
    press: { props: { states: 'press' } },
    open: { props: { states: 'hover open', attributes: { 'aria-expanded': 'true' } } },
    selected: { props: { states: 'selected', attributes: { 'aria-pressed': 'true' } } },
    slow: { props: { states: 'hover', transition: '100s linear' } },
    reversed: { props: { states: 'hover', transition: '100s linear', stagger: 'last' } },
    held: { props: { states: 'press', transition: '100s linear' } },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { PhaseCases };
