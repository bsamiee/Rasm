import { NumericScale } from '@rasm/web-interaction/scrubbing/scale';
import { Scrub } from '@rasm/web-interaction/scrubbing/scrub';
import { Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Scrubbed: { event: Scrub.Event } });

// --- [FIXTURES] ------------------------------------------------------------------------

const OffsetField = Html.component({ name: 'OffsetField', props: Schema.Struct({ ...Scrub.Args.fields, dir: Schema.optional(Schema.Literals(['ltr', 'rtl'])) }), model: Schema.Struct({ value: Schema.Finite, log: Schema.Array(Schema.String) }), message: Message }).make({
    init: ($) => ({ value: $.props.value, log: [] }),
    update: { Scrubbed: ($, { event }) => $.set({ value: event.value, log: Scrub.Event.guards.Changed(event) ? $.model.log : [...$.model.log, `${Scrub.Event.guards.Committed(event) ? 'set' : 'back to'} ${event.value}`] }) },
    view: (h, { value, log }) => {
        const { dir = 'ltr', ...args } = h.props;
        return h.div.attr('dir', dir).children(
            h.div
                .attrs({ role: 'spinbutton', tabindex: '0', 'aria-label': 'Offset', 'aria-valuenow': `${value}` })
                .style({ inlineSize: '160px', blockSize: '40px', cursor: 'ew-resize' })
                .onMount(Scrub({ ...args, value }).pipe(Mount.map((event) => Message.Scrubbed({ event }))))
                .children(`${value}`),
            h.output.attr('aria-label', 'Reports').children(log.join(' | ')),
        );
    },
});

const scale = NumericScale.make({ minimum: 0, maximum: 100, step: 0.5 });

// --- [COMPOSITION] ---------------------------------------------------------------------

const ScrubCases = Case.make(OffsetField, { offset: { props: { value: 10, scale } }, wheel: { props: { value: 10, scale, wheel: true } }, mirrored: { props: { value: 10, scale, dir: 'rtl' } }, open: { props: { value: 0, scale: NumericScale.make({ step: 1 }), axis: 'block' } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScrubCases };
