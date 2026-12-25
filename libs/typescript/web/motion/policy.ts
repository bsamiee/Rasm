import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html, HtmlSubscription } from 'effect/ui/html';

// --- [TYPES] ---------------------------------------------------------------------------

const Policy = Schema.Literals(['system', 'reduced', 'none']);

const Message = UiSchema.TaggedEnum({ Preferred: { reduced: Schema.Boolean } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const MotionPolicy = Html.component({ name: 'MotionPolicy', props: Schema.Struct({ policy: Policy }), model: Schema.Struct({ reduced: Schema.Boolean }), message: Message, shares: { value: ({ model, props: { policy } }) => (policy === 'system' && model.reduced ? 'reduced' : policy), schema: Policy } }).make({
    init: () => ({ reduced: false }),
    subscriptions: () => [HtmlSubscription.onMediaQuery('(prefers-reduced-motion: reduce)', (reduced) => Message.Preferred({ reduced }))],
    update: { Preferred: ($, { reduced }) => $.set({ reduced }) },
    parts: (p) => ({ region: p.part(Html.containerTags, (b) => b.attr('data-motion', p.props.policy === 'system' ? undefined : p.props.policy)) }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { MotionPolicy };
