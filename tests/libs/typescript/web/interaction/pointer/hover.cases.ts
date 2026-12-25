import { Hover } from '@rasm/web-interaction/pointer/hover';
import { Array, Option, Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Pointed: { row: Schema.Option(Schema.String) } });

// --- [FIXTURES] ------------------------------------------------------------------------

const LayerRows = Html.component({ name: 'LayerRows', props: Schema.Struct({ rows: Schema.Array(Schema.String) }), model: Schema.Struct({ log: Schema.Array(Schema.String) }), message: Message }).make({
    init: () => ({ log: [] }),
    update: { Pointed: ($, { row }) => $.evolve({ log: [...$.model.log, Option.getOrElse(row, () => 'none')] }) },
    view: (h, { log }) =>
        h.div.children(
            h.ul
                .attr('aria-label', 'Layers')
                .style({ blockSize: '160px', overflow: 'auto', margin: '0', padding: '0' })
                .onMount(Hover({ item: 'data-row' }).pipe(Mount.map((row) => Message.Pointed({ row }))))
                .children(h.props.rows.map((row) => h.li.key(row).attr('data-row', row).style({ blockSize: '40px' }).children(h.span.children(row)))),
            h.output.attr('aria-label', 'Reports').children(log.join(' ')),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const HoverCases = Case.make(LayerRows, { rows: { props: { rows: Array.makeBy(12, (at) => `L${at + 1}`) } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { HoverCases };
