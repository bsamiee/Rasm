import { NumericScale } from '@rasm/web-interaction/scrubbing/scale';
import { Scrub } from '@rasm/web-interaction/scrubbing/scrub';
import { Option, Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Scrubbed: { event: Scrub.Event }, Written: { value: Schema.Finite } });

// --- [FIXTURES] ------------------------------------------------------------------------

const OffsetField = Html.component({ name: 'OffsetField', props: Schema.Struct({ ...Scrub.Args.fields, dir: Schema.optional(Schema.Literals(['ltr', 'rtl'])), others: Schema.optional(Schema.Finite) }), model: Schema.Struct({ value: Schema.Finite, log: Schema.Array(Schema.String) }), message: Message }).make({
    init: ($) => ({ value: $.props.value, log: [] }),
    update: {
        Scrubbed: ($, { event }) => $.set({ value: event.value, log: [...$.model.log, ...Option.toArray(Scrub.Event.match(event, { Changed: () => Option.none(), Committed: ({ from, value }) => Option.some(`${from} to ${value}`), Reverted: ({ value }) => Option.some(`back to ${value}`) }))] }),
        Written: ($, { value }) => $.evolve({ value }),
    },
    view: (h, { value, log }) => {
        const { dir = 'ltr', others, ...args } = h.props;
        return h.div
            .attr('dir', dir)
            .style({ minBlockSize: '1600px' })
            .children(
                h.div
                    .attrs({ role: 'spinbutton', tabindex: '0', 'aria-label': 'Offset', 'aria-valuenow': `${value}` })
                    .style({ inlineSize: '160px', blockSize: '40px', cursor: 'ew-resize' })
                    .onMount(Scrub({ ...args, value }).pipe(Mount.map((event) => Message.Scrubbed({ event }))))
                    .children(`${value}`),
                others === undefined ? undefined : h.button.on('click', Message.Written({ value: others })).children('Write from elsewhere'),
                h.output.attr('aria-label', 'Reports').children(log.join(' | ')),
            );
    },
});

const scale = NumericScale.make({ minimum: 0, maximum: 100, step: 0.5 });

// --- [COMPOSITION] ---------------------------------------------------------------------

const ScrubCases = Case.make(OffsetField, {
    offset: { props: { value: 10, scale } },
    coarse: { props: { value: 10, scale, coarse: 20 } },
    wheel: { props: { value: 10, scale, wheel: true } },
    lowest: { props: { value: 0, scale, wheel: true } },
    shared: { props: { value: 10, scale, others: 70 } },
    mirrored: { props: { value: 10, scale, dir: 'rtl' } },
    open: { props: { value: 0, scale: NumericScale.make({ step: 1 }), axis: 'block' } },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScrubCases };
