import { Schema } from 'effect';
import { Component, UiSchema } from 'effect/ui';
import { HtmlSubscription } from 'effect/ui/html';
import { Transition } from '#/transition';
import { MotionValue } from '#/value';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Retargeted: {}, Advanced: { delta: Schema.Finite } });

const Events = UiSchema.TaggedEnum({ Settled: { value: Schema.Finite } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const ValueAnimation = Component.define({ name: 'ValueAnimation', props: Schema.Struct({ to: Schema.Finite, from: Schema.optionalKey(Schema.Finite), transition: Transition }), model: Schema.Struct({ value: MotionValue, now: Schema.Finite }), message: Message, events: Events }).make({
    init: ({ props: { from, to } }) => ({ value: MotionValue.make({ from: from ?? to, to, velocity: 0, since: 0 }), now: 0 }),
    onPropsChange: (props, previous) => (props.to === previous.to ? undefined : Message.Retargeted()),
    subscriptions: ({ model: { value, now }, props: { transition } }) => [!value.at(now, transition).settled && HtmlSubscription.onAnimationFrame((delta) => Message.Advanced({ delta }))],
    update: {
        Retargeted: ($) => $.set({ ...$.model, value: $.model.value.toward($.props.to, $.model.now, $.props.transition) }),
        Advanced: ($, { delta }) => {
            const now = $.model.now + delta;
            return $.set({ ...$.model, now }).emit(...($.model.value.at(now, $.props.transition).settled ? [Events.Settled({ value: $.props.to })] : []));
        },
    },
    parts: ({ props: { transition } }, { value, now }) => value.at(now, transition),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ValueAnimation };
