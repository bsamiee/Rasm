import { RovingFocus } from '@rasm/web-interaction/focus/roving';
import { Array, Number, Option, Record, Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Reported: { event: RovingFocus.Event }, Added: {}, Removed: {}, Regrouped: {}, Retried: {} });
const Sheet = Schema.Struct({ id: Schema.String, heading: Schema.optional(Schema.String), line: Schema.optional(Schema.Int), controls: Schema.Literals(['Rename', 'Delete', 'Note', 'Drag', 'Retry']).pipe(Schema.Array, Schema.optional) });

// --- [VALUES] --------------------------------------------------------------------------

const SYMBOLS = { Rename: '✎', Delete: '✕', Drag: '☰', Retry: '↻' } as const;
const changes: Record.ReadonlyRecord<string, typeof Message.Type> = { Delete: Message.Removed(), Insert: Message.Regrouped() };

// --- [OPERATIONS] ----------------------------------------------------------------------

const describe = RovingFocus.Event.match({ Moved: ({ id, shift, keepSelection }) => `${shift ? '+' : ''}${id}${keepSelection ? '*' : ''}`, Picked: ({ id }) => `open ${id}`, Toggled: ({ id }) => `mark ${id}`, RequestedScroll: ({ id }) => `seek ${id}` });

// --- [FIXTURES] ------------------------------------------------------------------------

const Register = Html.component({ name: 'Register', props: Schema.Struct({ groups: Schema.Array(Schema.Array(Schema.String)), lanes: Schema.Int, wrap: Schema.optional(Schema.Boolean) }), model: Schema.Struct({ first: Schema.Int, log: Schema.Array(Schema.String) }), message: Message }).make({
    init: () => ({ first: 0, log: [] }),
    update: ($, message) => {
        const lines = $.props.groups.flatMap(Array.chunksOf($.props.lanes));
        return Message.matchOrElse(
            message,
            { Reported: ({ event }) => $.set({ first: RovingFocus.Event.guards.RequestedScroll(event) ? Number.clamp(lines.findIndex((ids) => ids.includes(event.id)) - 2, { minimum: 0, maximum: Number.max(0, lines.length - 8) }) : $.model.first, log: [...$.model.log, describe(event)] }) },
            () => $.model,
        );
    },
    view: (h, { first, log }) => {
        const { groups, lanes, wrap } = h.props;
        return h.div.children(
            h.div
                .attrs({ role: 'listbox', 'aria-label': 'Register' })
                .style({ blockSize: '128px', inlineSize: `${lanes * 100}px`, overflow: 'hidden' })
                .onMount(RovingFocus({ order: { groups, lanes }, wrap }).pipe(Mount.map((event) => Message.Reported({ event }))))
                .children(
                    groups
                        .flatMap(Array.chunksOf(lanes))
                        .slice(first, first + 8)
                        .map((ids) =>
                            h.div
                                .key(ids[0])
                                .attr('role', 'presentation')
                                .style({ display: 'flex' })
                                .children(
                                    ids.map((id) =>
                                        h.div
                                            .key(id)
                                            .attrs({ role: 'option', 'aria-selected': 'false', [RovingFocus.item]: id })
                                            .style({ blockSize: '32px', inlineSize: '100px' })
                                            .children(id),
                                    ),
                                ),
                        ),
                ),
            h.output.attr('aria-label', 'Reports').children(log.join(' ')),
        );
    },
});

const SheetGrid = Html.component({
    name: 'SheetGrid',
    props: Schema.Struct({ ...RovingFocus.Args.fields, sheets: Schema.Array(Sheet), dir: Schema.optional(Schema.Literals(['ltr', 'rtl'])), gap: Schema.optional(Schema.Finite), width: Schema.optional(Schema.Finite), height: Schema.optional(Schema.Finite), checked: Schema.optional(Schema.Boolean) }),
    model: Schema.Struct({ sheets: Schema.Array(Sheet), at: Schema.Option(Schema.String), busy: Schema.Boolean, log: Schema.Array(Schema.String) }),
    message: Message,
}).make({
    init: ($) => ({ sheets: $.props.sheets, at: Option.none(), busy: false, log: [] }),
    update: {
        Reported: ($, { event }) => $.set({ ...$.model, log: [...$.model.log, describe(event)], at: RovingFocus.Event.guards.Moved(event) ? Option.some(event.id) : $.model.at }),
        Added: ($) => $.evolve({ sheets: [{ id: 'Cover' }, ...$.model.sheets] }),
        Removed: ($) => $.evolve({ sheets: $.model.sheets.filter(({ id }) => !Option.contains($.model.at, id)) }),
        Regrouped: ($) => $.evolve({ sheets: $.model.sheets.map((sheet) => (Option.contains($.model.at, sheet.id) ? { ...sheet, line: 9 } : sheet)) }),
        Retried: ($) => $.evolve({ busy: true }),
    },
    view: (h, { sheets, busy, log }) => {
        const { sheets: _, dir = 'ltr', gap = 8, width = 360, height, checked = false, ...args } = h.props;
        const cell = ({ id, heading, controls = [] }: typeof Sheet.Type) => [
            heading === undefined ? undefined : h.div.key(heading).style({ flex: '0 0 100%' }).children(heading),
            h.div
                .key(id)
                .attrs({ role: 'gridcell', 'aria-label': checked ? undefined : id, [RovingFocus.item]: id })
                .style({ inlineSize: '100px', minBlockSize: '48px', margin: `${gap / 2}px` })
                .children(
                    checked ? h.span.attr('aria-hidden', 'true').children('✓ ') : undefined,
                    id,
                    controls.map((control) =>
                        control === 'Note'
                            ? h.input.key(control).attrs({ 'aria-label': `${control} on ${id}`, [RovingFocus.widget]: '' })
                            : h.button
                                  .key(control)
                                  .attrs({ 'aria-label': `${control} ${id}`, [RovingFocus.widget]: control === 'Drag' ? 'inner' : '' })
                                  .disabled(control === 'Retry' && busy)
                                  .on('click', Message.Retried())
                                  .children(SYMBOLS[control]),
                    ),
                ),
        ];
        return h.div.attr('dir', dir).children(
            h.button.on('click', Message.Added()).children('Add cover'),
            h.div
                .attrs({ role: 'grid', 'aria-label': 'Sheets' })
                .style({ inlineSize: `${width}px`, blockSize: height === undefined ? 'auto' : `${height}px`, overflow: 'auto' })
                .on('keydown', ({ key }) => changes[key])
                .onMount(RovingFocus(args).pipe(Mount.map((event) => Message.Reported({ event }))))
                .children(Record.toEntries(Array.groupBy(sheets, ({ line = 0 }) => `${line}`)).map(([line, held]) => h.div.key(line).attr('role', 'row').style({ display: 'flex', flexWrap: 'wrap' }).children(held.flatMap(cell)))),
            h.button.on('click', Message.Removed()).children('Remove current'),
            h.output.attr('aria-label', 'Reports').children(log.join(' ')),
        );
    },
});

const ToolRow = Html.component({ name: 'ToolRow', props: Schema.Struct({ width: Schema.Finite }), model: Schema.Null, message: Message }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) =>
        h.div.children(
            h.div
                .attrs({ role: 'toolbar', 'aria-label': 'Tools', 'data-tools': '' })
                .style({ inlineSize: `${h.props.width}px`, display: 'flex' })
                .onMount(RovingFocus({ wrap: true }).pipe(Mount.map((event) => Message.Reported({ event }))))
                .children(
                    ['Pen', 'Line'].map((id) =>
                        h.button
                            .key(id)
                            .attrs({ [RovingFocus.item]: id, 'data-wide': id === 'Pen' ? '' : undefined })
                            .children(id),
                    ),
                    h.input.key('Scale').attrs({ [RovingFocus.item]: 'Scale', 'aria-label': 'Scale', value: '1:50', size: '6' }),
                    h.button.key('Fill').attr(RovingFocus.item, 'Fill').children('Fill'),
                ),
        ),
});

const levels = [1, 1, 2, 2, 3, 3, 1, 3, 2, 1].flatMap((count, level) => Array.makeBy(count, (at) => ({ id: `${level}.${at + 1}`, ...(at === 0 && { heading: `Level ${level}` }) })));
const ragged = [5, 2, 5, 1].flatMap((length, line) => Array.makeBy(length, (at) => ({ id: `${line + 1}${at + 1}`, line })));
const sheets = ['Plan', 'Section', 'Elevation', 'Detail', 'Schedule', 'Site', 'Roof'].map((id) => ({ id }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const RovingFocusCases = {
    ...Case.make(SheetGrid, {
        wrappedRows: { props: { sheets } },
        mirrored: { props: { sheets, dir: 'rtl' } },
        rounded: { props: { sheets, gap: -0.04 } },
        stacked: { props: { sheets, gap: -8 } },
        laps: { props: { sheets, wrap: true } },
        line: { props: { sheets: sheets.slice(0, 3), wrap: true } },
        column: { props: { sheets: sheets.slice(0, 3), wrap: true, width: 120 } },
        scrolling: { props: { sheets, wrap: true, width: 130, height: 120 } },
        ragged: { props: { sheets: ragged, width: 600 } },
        checked: { props: { sheets, typeahead: true, checked: true } },
        typeahead: { props: { sheets, typeahead: true, current: 'Elevation' } },
        levels: { props: { sheets: levels, wrap: true, height: 160 } },
        long: { props: { sheets: Array.makeBy(90, (at) => ({ id: `A${at + 1}` })) } },
        script: { props: { sheets: [...sheets, { id: '𞤀𞤣𞤤𞤢𞤥' }], typeahead: true } },
        controls: {
            props: {
                sheets: [
                    { id: 'Plan', controls: ['Rename'] },
                    { id: 'Section', controls: ['Rename', 'Delete'] },
                    { id: 'Elevation', controls: ['Note'] },
                    { id: 'Detail', controls: ['Drag'] },
                    { id: 'Site', controls: ['Retry'] },
                ],
            },
        },
    } as const),
    ...Case.make(Register, {
        register: { props: { groups: [Array.makeBy(500, (at) => `A${at + 1}`)], lanes: 1 } },
        columns: { props: { groups: [Array.makeBy(10, (at) => `A${at + 1}`)], lanes: 3, wrap: true } },
        months: { props: { groups: [5, 2, 5, 1].map((length, line) => Array.makeBy(length, (at) => `${line + 1}${at + 1}`)), lanes: 5 } },
    } as const),
    ...Case.make(ToolRow, { wide: { props: { width: 400 } } } as const),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { RovingFocusCases };
