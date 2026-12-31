import { Hold } from '@rasm/web-interaction/pointer/hold';
import { Duration, Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Reported: { event: Hold.Event }, Clicked: {}, Frozen: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const describe = Hold.Event.match({ Started: () => 'down', Held: ({ count }) => `held ${count}`, Ended: () => 'up', Cancelled: () => 'cancelled' });

// --- [FIXTURES] ------------------------------------------------------------------------

const DeleteButton = Html.component({ name: 'DeleteButton', props: Schema.Struct({ ...Hold.Args.fields, zoom: Schema.optional(Schema.Finite) }), model: Schema.Struct({ log: Schema.Array(Schema.String), clicks: Schema.Int, frozen: Schema.Boolean }), message: Message }).make({
    init: () => ({ log: [], clicks: 0, frozen: false }),
    update: { Reported: ($, { event }) => $.evolve({ log: [...$.model.log, describe(event)] }), Clicked: ($) => $.evolve({ clicks: (count) => count + 1 }), Frozen: ($) => $.evolve({ frozen: true }) },
    view: (h, { log, clicks, frozen }) => {
        const { zoom = 1, ...args } = h.props;
        return h.div.children(
            h.div.style({ inlineSize: '320px', blockSize: '160px' }).children(
                h.button
                    .attrs({ 'aria-description': 'Hold to delete', 'aria-label': 'Delete sheet' })
                    .style({ inlineSize: '120px', blockSize: '60px', padding: '0', border: '0', transform: `scale(${zoom})`, transformOrigin: 'top left' })
                    .onMount(Hold({ ...args, ...(frozen && { disabled: true }) }).pipe(Mount.map((event) => Message.Reported({ event }))))
                    .on('click', Message.Clicked())
                    .children(h.span.attrs({ 'data-testid': 'icon', 'aria-hidden': 'true' }).style({ display: 'inline-block', inlineSize: '20px', blockSize: '20px', outline: '1px solid' }), 'Delete'),
            ),
            h.button.on('click', Message.Frozen()).children('Freeze'),
            h.output.attr('aria-label', 'Reports').children(log.join(' ')),
            h.output.attr('aria-label', 'Clicks').children(`${clicks}`),
        );
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const HoldCases = Case.make(DeleteButton, {
    once: { props: { delay: Duration.millis(150) } },
    repeating: { props: { delay: Duration.millis(150), every: Duration.millis(60) } },
    patient: { props: { delay: Duration.hours(1) } },
    enlarged: { props: { delay: Duration.millis(150), zoom: 2 } },
    middle: { props: { button: 1, delay: Duration.hours(1) } },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { HoldCases };
