import { Placement } from '@rasm/web-interaction/drag/placement';
import { Transfer } from '@rasm/web-interaction/drag/transfer';
import { Array, HashSet, Record, Schema } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Lists = Placement.Region.fields.lists;

const Message = UiSchema.TaggedEnum({ Reported: { event: Transfer.Event }, Advanced: { id: Schema.String } });

const Model = Schema.Struct({ lists: Lists, lifted: Schema.Array(Schema.String), target: Placement.Target, log: Schema.Array(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const outside = Placement.Target.cases.Outside.make({});

const describe = Placement.Target.match({ Between: ({ container, before }) => `${container}/${before ?? 'end'}`, Edge: ({ container, side }) => `${container}.${side}`, Point: ({ container, x, y }) => `${container}@${x},${y}`, Outside: () => 'nowhere' });

const receive = (model: typeof Model.Type, event: typeof Transfer.Event.Type): typeof Model.Type =>
    Transfer.Event.match(event, {
        Lifted: ({ payload, target, by }) => ({ ...model, lifted: payload.ids, target, log: [...model.log, `${by} lifts ${payload.ids.join('+')}`] }),
        Hovered: ({ target }) => ({ ...model, target }),
        Dropped: (placement) => ({ lists: Placement.place(model.lists, placement, { key: String, copy: (id) => `${id} copy` }), lifted: [], target: outside, log: [...model.log, `${placement.effect} to ${describe(placement.target)}`] }),
        Cancelled: () => ({ ...model, lifted: [], target: outside, log: [...model.log, 'cancelled'] }),
    });

const marks = ({ lifted, target }: typeof Model.Type, id: string) => ({ 'data-lifted': lifted.includes(id) ? '' : undefined, 'data-before': Placement.Target.guards.Between(target) && target.before === id ? '' : undefined });

const moving = { translate: 'var(--transfer-x, 0) var(--transfer-y, 0)', opacity: '0.7', zIndex: '1', position: 'relative' } as const;

const look = ({ lifted, target }: typeof Model.Type, id: string) => ({ ...(lifted.includes(id) && moving), ...(Placement.Target.guards.Between(target) && target.before === id && { boxShadow: '0 -2px 0 0 currentColor' }) });

// --- [FIXTURES] ------------------------------------------------------------------------

const StatusBoard = Html.component({
    name: 'StatusBoard',
    props: Schema.Struct({ zones: Placement.Region.fields.zones, lists: Lists, selected: Schema.String.pipe(Schema.Array, Schema.optional), fixed: Schema.String.pipe(Schema.Array, Schema.optional), kinds: Placement.Region.fields.kinds, dir: Schema.optional(Schema.Literals(['ltr', 'rtl'])) }),
    model: Model,
    message: Message,
}).make({
    init: ($) => ({ lists: $.props.lists, lifted: [], target: outside, log: [] }),
    update: {
        Reported: ($, { event }) => $.set(receive($.model, event)),
        Advanced: ($, { id }) => {
            const names = Record.keys($.model.lists);
            const from = names.findIndex((name) => $.model.lists[name]?.includes(id) === true);
            const placement = Placement.make({ payload: { ids: [id], kinds: [], source: names[from] ?? '' }, target: Placement.Target.cases.Between.make({ container: names[from + 1] ?? names[from] ?? '', before: null }), effect: 'move' });
            return $.set({ ...$.model, lists: Placement.place($.model.lists, placement, { key: String, copy: String }) });
        },
    },
    view: (h, model) => {
        const { zones, kinds, selected = [], fixed = [], dir = 'ltr' } = h.props;
        return h.div.attr('dir', dir).children(
            h.div
                .style({ display: 'flex', gap: '16px', alignItems: 'start' })
                .onMount(Transfer({ zones, lists: model.lists, kinds, selected: HashSet.fromIterable(selected), fixed: HashSet.fromIterable(fixed) }).pipe(Mount.map((event) => Message.Reported({ event }))))
                .children(
                    Record.toEntries(model.lists).map(([name, ids]) =>
                        h.ul
                            .key(name)
                            .attrs({ 'aria-label': name, [Transfer.zone]: name })
                            .style({ inlineSize: '180px', minBlockSize: '160px', maxBlockSize: '260px', overflow: 'auto', margin: '0', padding: '0', listStyle: 'none', outline: '1px solid' })
                            .children(
                                ids.map((id) =>
                                    h.li
                                        .key(id)
                                        .attrs({ [Transfer.item]: id, ...marks(model, id) })
                                        .style({ blockSize: '40px', ...look(model, id) })
                                        .children(
                                            h.button.attrs({ 'aria-label': `Move ${id}`, [Transfer.handle]: '' }).children('::'),
                                            h.span.children(id),
                                            h.button
                                                .attrs({ 'aria-label': `Send ${id} on`, [Transfer.place]: '' })
                                                .on('click', Message.Advanced({ id }))
                                                .children('>'),
                                        ),
                                ),
                            ),
                    ),
                ),
            h.output.attr('aria-label', 'Reports').children(model.log.join(' | ')),
            h.output.attr('aria-label', 'Target').children(describe(model.target)),
            h.output.attr('aria-label', 'Lists').children(
                Record.toEntries(model.lists)
                    .map(([name, ids]) => `${name}: ${ids.join(' ')}`)
                    .join(' | '),
            ),
        );
    },
});

const LayerOutline = Html.component({ name: 'LayerOutline', props: Schema.Struct({ lists: Lists, open: Schema.Array(Schema.String), dir: Schema.optional(Schema.Literals(['ltr', 'rtl'])) }), model: Model, message: UiSchema.TaggedEnum({ Reported: { event: Transfer.Event } }) }).make({
    init: ($) => ({ lists: $.props.lists, lifted: [], target: outside, log: [] }),
    update: { Reported: ($, { event }) => $.set(receive($.model, event)) },
    view: (h, model) => {
        const { open, dir = 'ltr' } = h.props;
        const rows = (container: string, depth: number): readonly { readonly id: string; readonly depth: number }[] => (model.lists[container] ?? []).flatMap((id) => [{ id, depth }, ...(open.includes(id) ? rows(id, depth + 1) : [])]);
        return h.div.attr('dir', dir).children(
            h.div
                .attrs({ role: 'tree', 'aria-label': 'Layers', [Transfer.zone]: 'root' })
                .style({ inlineSize: '240px', outline: '1px solid' })
                .onMount(Transfer({ zones: [Placement.Zone.cases.Outline.make({ id: 'root', indent: 24 })], lists: model.lists }).pipe(Mount.map((event) => ({ _tag: 'Reported', event }) as const)))
                .children(
                    rows('root', 0).map(({ id, depth }) =>
                        h.div
                            .key(id)
                            .attrs({ role: 'treeitem', 'aria-level': `${depth + 1}`, 'aria-label': id, [Transfer.item]: id, ...marks(model, id) })
                            .style({ blockSize: '32px', paddingInlineStart: `${depth * 24}px`, ...look(model, id) })
                            .children(h.button.attrs({ 'aria-label': `Move ${id}`, [Transfer.handle]: '' }).children('::'), id),
                    ),
                ),
            h.output.attr('aria-label', 'Reports').children(model.log.join(' | ')),
            h.output.attr('aria-label', 'Target').children(describe(model.target)),
            h.output.attr('aria-label', 'Lists').children(
                Record.toEntries(model.lists)
                    .map(([name, ids]) => `${name}: ${ids.join(' ')}`)
                    .join(' | '),
            ),
        );
    },
});

const DockArea = Html.component({ name: 'DockArea', model: Model, message: UiSchema.TaggedEnum({ Reported: { event: Transfer.Event } }) }).make({
    init: () => ({ lists: { tabs: ['Plan', 'Section'] }, lifted: [], target: outside, log: [] }),
    update: { Reported: ($, { event }) => $.set(receive($.model, event)) },
    view: (h, model) =>
        h.div.children(
            h.div
                .onMount(
                    Transfer({ zones: [Placement.Zone.cases.Sequence.make({ id: 'tabs', axis: 'inline' }), Placement.Zone.cases.Edges.make({ id: 'pane', band: 0.25 }), Placement.Zone.cases.Surface.make({ id: 'canvas', grid: { x: 20, y: 20 } })], lists: model.lists, axis: 'inline' }).pipe(
                        Mount.map((event) => ({ _tag: 'Reported', event }) as const),
                    ),
                )
                .children(
                    h.div
                        .attrs({ 'aria-label': 'Tabs', role: 'group', [Transfer.zone]: 'tabs' })
                        .style({ display: 'flex', blockSize: '32px' })
                        .children(
                            (model.lists['tabs'] ?? []).map((id) =>
                                h.div
                                    .key(id)
                                    .attr(Transfer.item, id)
                                    .style({ inlineSize: '120px', ...look(model, id) })
                                    .children(h.button.attrs({ 'aria-label': `Move ${id}`, [Transfer.handle]: '' }).children(id)),
                            ),
                        ),
                    h.div.style({ display: 'flex', gap: '20px', marginBlockStart: '20px' }).children(
                        h.div
                            .attrs({ 'data-testid': 'pane', [Transfer.zone]: 'pane' })
                            .style({ inlineSize: '200px', blockSize: '200px', outline: '1px solid' })
                            .children('Split'),
                        h.div
                            .attrs({ 'data-testid': 'canvas', [Transfer.zone]: 'canvas' })
                            .style({ inlineSize: '200px', blockSize: '200px', outline: '1px solid' })
                            .children('Place'),
                    ),
                ),
            h.output.attr('aria-label', 'Reports').children(model.log.join(' | ')),
            h.output.attr('aria-label', 'Target').children(describe(model.target)),
        ),
});

const column = (id: string, limits: { readonly capacity?: number; readonly accepts?: readonly string[] } = {}) => Placement.Zone.cases.Sequence.make({ id, axis: 'block', ...limits });

const lists = { Draft: ['Plan', 'Section', 'Detail'], Review: ['Roof'], Issued: [] };

// --- [COMPOSITION] ---------------------------------------------------------------------

const TransferCases = {
    ...Case.make(StatusBoard, {
        board: { props: { zones: [column('Draft'), column('Review'), column('Issued')], lists } },
        mirrored: { props: { zones: [column('Draft'), column('Review'), column('Issued')], lists, dir: 'rtl' } },
        limits: { props: { zones: [column('Draft'), column('Review', { capacity: 1 }), column('Issued', { accepts: ['sheet'] })], lists, kinds: { Plan: 'sheet', Section: 'note' }, fixed: ['Detail'] } },
        several: { props: { zones: [column('Draft'), column('Review'), column('Issued')], lists, selected: ['Section', 'Detail', 'Roof'] } },
        long: { props: { zones: [column('Draft'), column('Review')], lists: { Draft: ['Plan'], Review: Array.makeBy(30, (at) => `R${at + 1}`) } } },
    } as const),
    ...Case.make(LayerOutline, { outline: { props: { lists: { root: ['Walls', 'Doors', 'Notes'], Walls: ['Inner', 'Outer'], Doors: [] }, open: ['Walls', 'Doors'] } }, closed: { props: { lists: { root: ['Walls', 'Doors', 'Notes'], Walls: ['Inner', 'Outer'], Doors: [] }, open: [] } } } as const),
    ...Case.make(DockArea, { dock: {} } as const),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TransferCases };
