import { PropertyTransition } from '@rasm/web-motion/property-transition';
import { Transition } from '@rasm/web-motion/transition';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Set: { level: Schema.Finite } });

// --- [FIXTURES] ------------------------------------------------------------------------

const Tank = Html.component({ name: 'Tank', model: Schema.Struct({ level: Schema.Finite }), message: Message }).make({
    init: () => ({ level: 0 }),
    update: { Set: ($, { level }) => $.set({ level }) },
    view: (h, { level }) =>
        h.div.style({ display: 'grid', gap: '8px', inlineSize: '200px' }).children(
            h.div
                .attrs({ role: 'meter', 'aria-label': 'Tank', 'aria-valuemin': '0', 'aria-valuemax': '1', 'aria-valuenow': `${level}` })
                .style({ blockSize: '200px', background: 'var(--color-accent-fill, teal)', clipPath: 'inset(calc((1 - var(--level)) * 100%) 0 0)', transform: 'skewY(calc(var(--level-velocity) * 1deg))' })
                .onMount(PropertyTransition({ properties: { '--level': { to: level } }, transition: Transition.spring('400 millis') })),
            h.button.on('click', Message.Set({ level: 1 })).children('Fill'),
            h.button.on('click', Message.Set({ level: 0 })).children('Drain'),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const PropertyTransitionCases = Case.make(Tank, { gauge: { props: {} } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { PropertyTransitionCases };
