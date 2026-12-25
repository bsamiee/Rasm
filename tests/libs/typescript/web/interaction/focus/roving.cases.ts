import { RovingFocus } from '@rasm/web-interaction/focus/roving';
import { Array, Number, Option, Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Sheet = Schema.Struct({ id: Schema.String, controls: Schema.Literals(['Rename', 'Delete', 'Note', 'Drag']).pipe(Schema.Array, Schema.optional), heading: Schema.optional(Schema.String) });

const Message = UiSchema.TaggedEnum({ Reported: { event: RovingFocus.Event }, Added: {}, Removed: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const describe = RovingFocus.Event.match({ Moved: ({ id, shift, keep }) => `${shift ? '+' : ''}${id}${keep ? '*' : ''}`, Activated: ({ id }) => `open ${id}`, Toggled: ({ id }) => `mark ${id}`, Sought: ({ id }) => `seek ${id}` });

const SheetGrid = Html.component({
    name: 'SheetGrid',
    props: Schema.Struct({ ...RovingFocus.Args.fields, sheets: Schema.Array(Sheet), dir: Schema.optional(Schema.Literals(['ltr', 'rtl'])), gap: Schema.optional(Schema.Finite), height: Schema.optional(Schema.Finite) }),
    model: Schema.Struct({ sheets: Schema.Array(Sheet), at: Schema.Option(Schema.String), log: Schema.Array(Schema.String) }),
    message: Message,
}).make({
    init: ($) => ({ sheets: $.props.sheets, at: Option.none(), log: [] }),
    update: {
        Reported: ($, { event }) => $.set({ ...$.model, log: [...$.model.log, describe(event)], at: RovingFocus.Event.guards.Moved(event) ? Option.some(event.id) : $.model.at }),
        Added: ($) => $.evolve({ sheets: [{ id: 'Cover' }, ...$.model.sheets] }),
        Removed: ($) => $.evolve({ sheets: $.model.sheets.filter(({ id }) => !Option.contains($.model.at, id)) }),
    },
    view: (h, { sheets, log }) => {
        const { sheets: _, dir = 'ltr', gap = 8, height, ...args } = h.props;
        return h.div.attr('dir', dir).children(
            h.button.on('click', Message.Added()).children('Add cover'),
            h.div
                .attrs({ role: 'grid', 'aria-label': 'Sheets' })
                .style({ inlineSize: '360px', ...(height !== undefined && { blockSize: `${height}px`, overflow: 'auto' }) })
                .on('keydown', ({ key }) => (key === 'Delete' ? Message.Removed() : undefined))
                .onMount(RovingFocus(args).pipe(Mount.map((event) => Message.Reported({ event }))))
                .children(
                    h.div
                        .attr('role', 'row')
                        .style({ display: 'flex', flexWrap: 'wrap' })
                        .children(
                            sheets.flatMap(({ id, heading, controls = [] }) => [
                                heading === undefined ? undefined : h.div.key(heading).style({ flex: '0 0 100%' }).children(heading),
                                h.div
                                    .key(id)
                                    .attrs({ role: 'gridcell', 'aria-label': id, [RovingFocus.item]: id })
                                    .style({ inlineSize: '100px', minBlockSize: '48px', margin: `${gap / 2}px` })
                                    .children(
                                        id,
                                        controls.map((control) =>
                                            control === 'Note'
                                                ? h.input.key(control).attrs({ 'aria-label': `${control} on ${id}`, [RovingFocus.widget]: '' })
                                                : h.button
                                                      .key(control)
                                                      .attrs({ 'aria-label': `${control} ${id}`, [RovingFocus.widget]: control === 'Drag' ? 'inner' : '' })
                                                      .children(control),
                                        ),
                                    ),
                            ]),
                        ),
                ),
            h.button.on('click', Message.Removed()).children('Remove current'),
            h.output.attr('aria-label', 'Reports').children(log.join(' ')),
        );
    },
});

const sheets = ['Plan', 'Section', 'Elevation', 'Detail', 'Schedule', 'Site', 'Roof'].map((id) => ({ id }));

const levels = [1, 1, 2, 2, 3, 3, 1, 3, 2, 1].flatMap((count, level) => Array.makeBy(count, (at) => ({ id: `${level}.${at + 1}`, ...(at === 0 && { heading: `Level ${level}` }) })));

const Register = Html.component({ name: 'Register', props: Schema.Struct({ count: Schema.Int, lanes: Schema.Int, wrap: Schema.optional(Schema.Boolean) }), model: Schema.Struct({ first: Schema.Int, log: Schema.Array(Schema.String) }), message: Message }).make({
    init: () => ({ first: 0, log: [] }),
    update: ($, message) => {
        const ids = Array.makeBy($.props.count, (at) => `A${at + 1}`);
        return Message.matchOrElse(message, { Reported: ({ event }) => $.set({ first: RovingFocus.Event.guards.Sought(event) ? Number.clamp(ids.indexOf(event.id) - 2, { minimum: 0, maximum: ids.length - 8 }) : $.model.first, log: [...$.model.log, describe(event)] }) }, () => $.model);
    },
    view: (h, { first, log }) => {
        const { count, lanes, wrap } = h.props;
        const ids = Array.makeBy(count, (at) => `A${at + 1}`);
        return h.div.children(
            h.div
                .attrs({ role: 'listbox', 'aria-label': 'Register' })
                .style({ blockSize: '128px', overflow: 'hidden', display: 'grid', gridTemplateColumns: `repeat(${lanes}, 1fr)` })
                .onMount(RovingFocus({ order: { ids, lanes }, wrap }).pipe(Mount.map((event) => Message.Reported({ event }))))
                .children(
                    ids.slice(first, first + 8 * lanes).map((id) =>
                        h.div
                            .key(id)
                            .attrs({ role: 'option', 'aria-selected': 'false', [RovingFocus.item]: id })
                            .style({ blockSize: '32px' })
                            .children(id),
                    ),
                ),
            h.output.attr('aria-label', 'Reports').children(log.join(' ')),
        );
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const RovingCases = Case.make(SheetGrid, {
    wrappedRows: { props: { sheets } },
    mirrored: { props: { sheets, dir: 'rtl' } },
    rounded: { props: { sheets, gap: -0.04 } },
    stacked: { props: { sheets, gap: -8 } },
    laps: { props: { sheets, wrap: true } },
    levels: { props: { sheets: levels, wrap: true, height: 160 } },
    long: { props: { sheets: Array.makeBy(90, (at) => ({ id: `A${at + 1}` })) } },
    typeahead: { props: { sheets, typeahead: true, current: 'Elevation' } },
    script: { props: { sheets: [...sheets, { id: '𞤀𞤣𞤤𞤢𞤥' }], typeahead: true } },
    controls: {
        props: {
            sheets: [
                { id: 'Plan', controls: ['Rename'] },
                { id: 'Section', controls: ['Rename', 'Delete'] },
                { id: 'Elevation', controls: ['Note'] },
                { id: 'Detail', controls: ['Drag'] },
            ],
        },
    },
} as const);

const RegisterCases = Case.make(Register, { long: { props: { count: 500, lanes: 1 } }, columns: { props: { count: 10, lanes: 3, wrap: true } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { RegisterCases, RovingCases };
