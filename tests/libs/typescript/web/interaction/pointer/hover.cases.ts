import { Hover } from '@rasm/web-interaction/pointer/hover';
import { Array, Boolean, Duration, Option, Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Pointed: { row: Schema.Option(Schema.String) }, Stepped: {}, Frozen: {} });

const SheetMessage = UiSchema.TaggedEnum({ Pointed: { sheet: Schema.Option(Schema.String) } });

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
                .attrs({ 'aria-label': 'Layers', tabindex: '0' })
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

const SheetPreviews = Html.component({ name: 'SheetPreviews', props: Schema.Struct({ sheets: Schema.Array(Schema.String) }), model: Schema.Struct({ log: Schema.Array(Schema.String), shown: Schema.Option(Schema.String) }), message: SheetMessage }).make({
    init: () => ({ log: [], shown: Option.none() }),
    update: { Pointed: ($, { sheet }) => $.evolve({ log: [...$.model.log, Option.getOrElse(sheet, () => 'none')], shown: sheet }) },
    view: (h, { log, shown }) =>
        h.div.style({ position: 'relative', blockSize: '400px' }).children(
            h.ul
                .attr('aria-label', 'Sheets')
                .style({ position: 'absolute', insetInlineStart: '0', insetBlockStart: '40px', inlineSize: '200px', margin: '0', padding: '0' })
                .onMount(Hover({ item: 'data-sheet', popup: '[data-preview]', grace: Duration.minutes(1) }).pipe(Mount.map((sheet) => SheetMessage.Pointed({ sheet }))))
                .children(h.props.sheets.map((sheet) => h.li.key(sheet).attr('data-sheet', sheet).style({ blockSize: '40px' }).children(sheet))),
            Option.match(shown, {
                onNone: () => undefined,
                onSome: (sheet) =>
                    h.aside
                        .attrs({ 'data-preview': '', 'aria-label': 'Preview' })
                        .style({ position: 'absolute', insetInlineStart: '240px', insetBlockStart: '0', inlineSize: '300px', blockSize: '320px' })
                        .children(h.button.children(`Open ${sheet}`)),
            }),
            h.iframe.attr('title', 'Notes').style({ position: 'absolute', insetInlineStart: '600px', insetBlockStart: '0', inlineSize: '200px', blockSize: '320px' }),
            h.output.attr('aria-label', 'Previews').style({ position: 'absolute', insetBlockEnd: '0' }).children(log.join(' ')),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const HoverCases = { ...Case.make(LayerRows, { rows: { props: { rows: Array.makeBy(12, (at) => `L${at + 1}`) } } } as const), ...Case.make(SheetPreviews, { previews: { props: { sheets: Array.makeBy(6, (at) => `S${at + 1}`) } } } as const) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { HoverCases };
