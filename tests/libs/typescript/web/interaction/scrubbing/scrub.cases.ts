import { NumericScale } from '@rasm/web-interaction/scrubbing/numeric-scale';
import { Scrub } from '@rasm/web-interaction/scrubbing/scrub';
import { Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Direction = Schema.optional(Schema.Literals(['ltr', 'rtl']));
const Message = UiSchema.TaggedEnum({ Scrubbed: { event: Scrub.Event }, Written: { value: Schema.Finite } });
const PlaneMessage = UiSchema.TaggedEnum({ Scrubbed: { event: Scrub.Plane.Event } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const said = Scrub.Event.match({ Updated: () => [], Committed: ({ from, value }) => [`${from} to ${value}`], Reverted: ({ value }) => [`back to ${value}`] });

const place = ({ inline, block }: { readonly inline: number; readonly block: number }) => `${inline},${block}`;
const shown = Scrub.Plane.Event.match({ Updated: () => [], Committed: ({ from, ...to }) => [`${place(from)} to ${place(to)}`], Reverted: (to) => [`back to ${place(to)}`] });

// --- [FIXTURES] ------------------------------------------------------------------------

const OffsetField = Html.component({ name: 'OffsetField', props: Schema.Struct({ ...Scrub.Args.fields, dir: Direction, others: Schema.optional(Schema.Finite) }), model: Schema.Struct({ value: Schema.Finite, log: Schema.Array(Schema.String) }), message: Message }).make({
    init: ($) => ({ value: $.props.value, log: [] }),
    update: { Scrubbed: ($, { event }) => $.set({ value: event.value, log: [...$.model.log, ...said(event)] }), Written: ($, { value }) => $.evolve({ value }) },
    view: (h, { value, log }) => {
        const { dir = 'ltr', others, ...args } = h.props;
        return h.div
            .attr('dir', dir)
            .style({ minBlockSize: '1600px', lineHeight: '20px' })
            .children(
                h.div
                    .attrs({ role: 'spinbutton', tabindex: '0', 'aria-label': 'Offset', 'aria-valuenow': `${value}` })
                    .style({ inlineSize: '160px', blockSize: '40px', cursor: 'ew-resize' })
                    .onMount(Scrub({ ...args, value }).pipe(Mount.map((event) => Message.Scrubbed({ event }))))
                    .children(`${value}`),
                others === undefined
                    ? undefined
                    : h.button
                          .style({ minBlockSize: '24px' })
                          .on('click', Message.Written({ value: others }))
                          .children('Write from elsewhere'),
                h.output.attr('aria-label', 'Reports').children(log.join(' | ')),
            );
    },
});

const FocalPoint = Html.component({ name: 'FocalPoint', props: Schema.Struct({ ...Scrub.Plane.Args.fields, dir: Direction }), model: Schema.Struct({ inline: Schema.Finite, block: Schema.Finite, log: Schema.Array(Schema.String) }), message: PlaneMessage }).make({
    init: ($) => ({ inline: $.props.inline.value, block: $.props.block.value, log: [] }),
    update: { Scrubbed: ($, { event }) => $.set({ inline: event.inline, block: event.block, log: [...$.model.log, ...shown(event)] }) },
    view: (h, { inline, block, log }) => {
        const { dir = 'ltr', ...args } = h.props;
        return h.div.attr('dir', dir).children(
            h.div
                .attrs({ role: 'group', tabindex: '0', 'aria-label': 'Focal point' })
                .style({ inlineSize: '160px', blockSize: '120px', outline: '1px solid' })
                .onMount(Scrub.Plane({ ...args, inline: { ...args.inline, value: inline }, block: { ...args.block, value: block } }).pipe(Mount.map((event) => PlaneMessage.Scrubbed({ event })))),
            h.output.attr('aria-label', 'Reports').children(log.join(' | ')),
        );
    },
});

const scale = NumericScale.make({ minimum: 0, maximum: 100, step: 0.5 });
const percent = NumericScale.make({ minimum: 0, maximum: 100, step: 1 });

// --- [COMPOSITION] ---------------------------------------------------------------------

const ScrubCases = {
    ...Case.make(OffsetField, {
        offset: { props: { value: 10, scale } },
        coarse: { props: { value: 10, scale, coarse: 20 } },
        wheel: { props: { value: 10, scale, wheel: 'both' } },
        lowest: { props: { value: 0, scale, wheel: 'both' } },
        ruler: { props: { value: 10, scale, wheel: 'inline', inverted: true } },
        shared: { props: { value: 10, scale, others: 70 } },
        mirrored: { props: { value: 10, scale, dir: 'rtl' } },
        open: { props: { value: 0, scale: NumericScale.make({ step: 1 }), axis: 'block' } },
    } as const),
    ...Case.make(FocalPoint, { plane: { props: { inline: { value: 30, scale: percent }, block: { value: 40, scale: percent } } }, mirroredPlane: { props: { inline: { value: 30, scale: percent }, block: { value: 40, scale: percent }, dir: 'rtl' } } } as const),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScrubCases };
