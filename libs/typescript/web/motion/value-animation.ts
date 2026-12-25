import { Schema } from 'effect';
import { Component, UiSchema } from 'effect/ui';
import { HtmlSubscription } from 'effect/ui/html';
import { MotionPolicy } from '#/policy';
import { Transition } from '#/transition';
import { MotionValue } from '#/value';

// --- [TYPES] ---------------------------------------------------------------------------

const Props = Schema.Struct({ to: Schema.Finite, from: Schema.optionalKey(Schema.Finite), transition: Transition, travels: Schema.optionalKey(Schema.Boolean) });

const Message = UiSchema.TaggedEnum({ Retargeted: {}, Advanced: { delta: Schema.Finite }, Preferred: { reduced: Schema.Boolean } });

const Events = UiSchema.TaggedEnum({ Settled: { value: Schema.Finite } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const ValueAnimation = Component.define({ name: 'ValueAnimation', props: Props, model: Schema.Struct({ value: MotionValue, elapsed: Schema.Finite, reduced: Schema.Boolean }), message: Message, events: Events, reads: { motion: { provider: MotionPolicy, optional: true } } }).make({
    init: ({ props: { from, to } }) => ({ value: MotionValue.make({ from: from ?? to, to, velocity: 0, startTime: 0 }), elapsed: 0, reduced: false }),
    onPropsChange: (props, previous) => (props.to === previous.to ? undefined : Message.Retargeted()),
    subscriptions: ({ model: { value, elapsed }, props: { transition } }) => [HtmlSubscription.onMediaQuery('(prefers-reduced-motion: reduce)', (reduced) => Message.Preferred({ reduced })), !value.sample(elapsed, transition).settled && HtmlSubscription.onAnimationFrame((delta) => Message.Advanced({ delta }))],
    update: ($, message) => {
        const { to, transition, travels = true } = $.props;
        const { motion = $.model.reduced ? 'reduced' : 'system' } = $.reads;
        const step = (delta: number) => {
            const elapsed = $.model.elapsed + delta;
            const value = motion === 'disabled' || (motion === 'reduced' && travels) ? MotionValue.rest(to) : $.model.value.retarget(to, elapsed, transition);
            return $.evolve({ elapsed, value }).emit(...(value.sample(elapsed, transition).settled ? [Events.Settled({ value: to })] : []));
        };
        return Message.match(message, { Preferred: ({ reduced }) => $.evolve({ reduced }), Retargeted: () => step(0), Advanced: ({ delta }) => step(delta) });
    },
    parts: ({ props: { transition } }, { value, elapsed }) => value.sample(elapsed, transition),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ValueAnimation };
