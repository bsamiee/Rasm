import { Hold } from '@rasm/web-interaction/pointer/hold';
import { Duration, Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Reported: { event: Hold.Event }, Clicked: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const describe = Hold.Event.match({ Started: () => 'down', Held: ({ count }) => `held ${count}`, Ended: () => 'up', Cancelled: () => 'cancelled' });

const DeleteButton = Html.component({ name: 'DeleteButton', props: Schema.Struct(Hold.Args.fields), model: Schema.Struct({ log: Schema.Array(Schema.String), clicks: Schema.Int }), message: Message }).make({
    init: () => ({ log: [], clicks: 0 }),
    update: { Reported: ($, { event }) => $.evolve({ log: [...$.model.log, describe(event)] }), Clicked: ($) => $.evolve({ clicks: (count) => count + 1 }) },
    view: (h, { log, clicks }) =>
        h.div.children(
            h.button
                .attr('aria-description', 'Hold to delete')
                .style({ inlineSize: '120px', blockSize: '60px' })
                .onMount(Hold(h.props).pipe(Mount.map((event) => Message.Reported({ event }))))
                .on('click', Message.Clicked())
                .children('Delete sheet'),
            h.output.attr('aria-label', 'Reports').children(log.join(' ')),
            h.output.attr('aria-label', 'Clicks').children(`${clicks}`),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const HoldCases = Case.make(DeleteButton, { once: { props: { delay: Duration.millis(150) } }, repeating: { props: { delay: Duration.millis(150), every: Duration.millis(60) } }, untimed: { props: {} } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { HoldCases };
