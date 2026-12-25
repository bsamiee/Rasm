import { MotionPolicy } from '@rasm/web-motion/policy';
import { Transition } from '@rasm/web-motion/transition';
import { ValueAnimation } from '@rasm/web-motion/value-animation';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Props = Schema.Struct({ policy: MotionPolicy.Policy, hasTravel: Schema.optionalKey(Schema.Boolean) });

const Message = UiSchema.TaggedEnum({ Counted: {}, Settled: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const Counter = Html.component({ name: 'Counter', props: Props, model: Schema.Struct({ to: Schema.Finite, settled: Schema.Int }), message: Message }).make({
    init: () => ({ to: 0, settled: 0 }),
    update: { Counted: ($) => $.evolve({ to: 480 }), Settled: ($) => $.evolve({ settled: $.model.settled + 1 }) },
    view: (h, { to, settled }) => {
        const { policy, ...options } = h.props;
        return MotionPolicy(h, {
            props: { policy },
            view: (motion) =>
                motion
                    .region(h.main)
                    .children(
                        h.button.on('click', Message.Counted()).children('Count'),
                        ValueAnimation(h, { props: { to, transition: Transition.spring('4 seconds'), ...options }, onEmit: { Settled: () => Message.Settled() }, view: ({ value }) => h.output.attr('aria-label', 'Drawings').children(`${Math.round(value)}`) }),
                        h.output.attr('aria-label', 'Settled').children(`${settled}`),
                    ),
        });
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ValueAnimationCases = Case.make(Counter, { counting: { props: Props.make({ policy: 'system' }) }, reduced: { props: Props.make({ policy: 'reduced' }) }, fading: { props: Props.make({ policy: 'reduced', hasTravel: false }) } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { ValueAnimationCases };
