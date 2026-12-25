import { Number, Order, Schema } from 'effect';
import { Component, UiSchema } from 'effect/ui';
import { Html, HtmlSubscription } from 'effect/ui/html';

// --- [TYPES] ---------------------------------------------------------------------------

const Policy = Schema.Literals(['system', 'reduced', 'disabled']);

const Message = UiSchema.TaggedEnum({ Preferred: { reduced: Schema.Boolean } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const Inherited = Component.sharedKey({ name: 'MotionPolicy', schema: Policy });

const stricter = Order.max(Order.mapInput(Number.Order, (policy: typeof Policy.Type) => Policy.literals.indexOf(policy)));

const MotionPolicy = Object.assign(
    Html.component({
        name: 'MotionPolicy',
        props: Schema.Struct({ policy: Schema.optionalKey(Policy) }),
        model: Schema.Struct({ reduced: Schema.Boolean }),
        message: Message,
        reads: { inherited: { provider: Inherited, optional: true } },
        shares: { key: Inherited, value: ({ model, props: { policy = 'system' }, reads: { inherited = 'system' } }) => stricter(inherited, stricter(policy, model.reduced ? 'reduced' : 'system')), schema: Policy },
    }).make({
        init: () => ({ reduced: false }),
        subscriptions: () => [HtmlSubscription.onMediaQuery('(prefers-reduced-motion: reduce)', (reduced) => Message.Preferred({ reduced }))],
        update: { Preferred: ($, { reduced }) => $.set({ reduced }) },
        parts: (p) => ({ region: p.part(Html.containerTags, (b) => b.attr('data-motion', p.props.policy === 'system' ? undefined : p.props.policy)) }),
    }),
    { Policy },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { MotionPolicy };
