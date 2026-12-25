import { Hover } from '@rasm/web-interaction/pointer/hover';
import { Array, Boolean, Option, Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Pointed: { row: Schema.Option(Schema.String) }, Stepped: {}, Frozen: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const LayerRows = Html.component({ name: 'LayerRows', props: Schema.Struct({ rows: Schema.Array(Schema.String) }), model: Schema.Struct({ log: Schema.Array(Schema.String), current: Schema.UndefinedOr(Schema.String), frozen: Schema.Boolean }), message: Message }).make({
    init: () => ({ log: [], current: undefined, frozen: false }),
    update: {
        Pointed: ($, { row }) => $.evolve({ log: [...$.model.log, Option.getOrElse(row, () => 'none')], current: Option.getOrElse(row, () => $.model.current) }),
        Stepped: ($) => $.evolve({ current: $.props.rows[$.props.rows.indexOf($.model.current ?? '') + 1] }),
        Frozen: ($) => $.evolve({ frozen: Boolean.not }),
    },
    view: (h, { log, current, frozen }) =>
        h.div.children(
            h.ul
                .attr('aria-label', 'Layers')
                .style({ blockSize: '160px', overflow: 'auto', margin: '0', padding: '0' })
                .onMount(Hover({ item: 'data-row', current, suppressed: frozen }).pipe(Mount.map((row) => Message.Pointed({ row }))))
                .children(
                    h.props.rows.map((row) =>
                        h.li
                            .key(row)
                            .attrs({ 'data-row': row, 'aria-current': row === current ? 'true' : undefined })
                            .style({ blockSize: '40px', background: row === current ? 'highlight' : 'canvas' })
                            .children(h.span.children(row)),
                    ),
                ),
            h.button.on('click', Message.Stepped()).children('Next layer'),
            h.button
                .attr('aria-pressed', frozen ? 'true' : 'false')
                .on('click', Message.Frozen())
                .children('Hold still'),
            h.output.attr('aria-label', 'Reports').children(log.join(' ')),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const HoverCases = Case.make(LayerRows, { rows: { props: { rows: Array.makeBy(12, (at) => `L${at + 1}`) } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { HoverCases };
