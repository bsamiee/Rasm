import { DragDrop } from '@rasm/web-interaction/drag/drop';
import { DragPlacement } from '@rasm/web-interaction/drag/placement';
import { Array, Duration, HashSet, Option, Record, Schema, Struct } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const planes = { flat: {}, turned: { rotate: '8deg', scale: '0.7', transformOrigin: '0 0' } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Spot = Schema.Struct({ x: Schema.Finite, y: Schema.Finite });

const Message = UiSchema.TaggedEnum({ Dragged: { event: DragDrop.Event }, Answered: { isAgreed: Schema.Boolean }, Pushed: {}, Withdrawn: {} });

const Model = Schema.Struct({ lists: DragPlacement.Board.fields.lists, spots: Schema.Record(Schema.String, Spot), asked: Schema.Option(DragDrop.Event.cases.Dropped), carried: Schema.Array(Schema.String), log: Schema.Array(Schema.String), aim: Schema.String, isPushed: Schema.Boolean });

// --- [OPERATIONS] ----------------------------------------------------------------------

const describe = DragPlacement.Place.match({ Between: ({ list, before }) => `${list}/${before ?? 'end'}`, On: ({ id, side }) => `${id}.${side}`, At: ({ id, x, y }) => `${id}@${Math.round(x)},${Math.round(y)}` });

const describeRefusal = DragPlacement.Refusal.match({ Type: () => 'type', Full: ({ capacity }) => `full at ${capacity}`, Inside: () => 'inside itself', Pinned: () => 'pinned', Refused: ({ reason }) => reason });

const settle = ({ lists, spots, ...model }: typeof Model.Type, drop: typeof DragDrop.Event.cases.Dropped.Type): typeof Model.Type => ({
    ...model,
    lists: DragPlacement.apply(lists, drop, { key: String, copy: (id) => `${id} copy`, bring: String }),
    spots: { ...spots, ...(DragPlacement.Place.guards.At(drop.place) && { [drop.payload.activeId ?? '']: Struct.pick(drop.place, ['x', 'y']) }) },
});

// --- [FIXTURES] ------------------------------------------------------------------------

const DrawingBoard = Html.component({
    name: 'DrawingBoard',
    props: Schema.Struct({
        ...Struct.omit(DragDrop.Args.fields, ['pending', 'closed', 'refused']),
        spots: Schema.optional(Schema.Record(Schema.String, Spot)),
        plane: Schema.optional(Schema.Literals(['flat', 'turned'])),
        dir: Schema.optional(Schema.Literals(['ltr', 'rtl'])),
        listDir: Schema.optional(Schema.Literals(['ltr', 'rtl'])),
        draws: Schema.optional(Schema.Literals(['columns', 'plain', 'tree', 'grid', 'links'])),
        asks: Schema.optional(Schema.Boolean),
        pages: Schema.optional(Schema.Boolean),
    }),
    model: Model,
    message: Message,
}).make({
    init: ({ props }) => ({ lists: props.lists, spots: props.spots ?? {}, asked: Option.none(), carried: [], log: [], aim: 'nowhere', isPushed: false }),
    update: {
        Dragged: ($, { event }) =>
            DragDrop.Event.match(event, {
                Lifted: ({ payload, by }) => $.evolve({ carried: payload.ids, log: [...$.model.log, `${by} lifts ${payload.ids.join('+')}`] }),
                Targeted: ({ place, refusal }) => $.evolve({ aim: Option.match(refusal, { onNone: () => Option.match(place, { onNone: () => 'nowhere', onSome: describe }), onSome: describeRefusal }) }),
                Rested: ({ place }) => $.evolve({ log: [...$.model.log, `rests at ${describe(place)}`] }),
                Dropped: (drop) => {
                    const model = { ...$.model, carried: [], aim: 'nowhere', log: [...$.model.log, `${drop.operation} to ${describe(drop.place)}`] };
                    return $.set($.props.asks === true ? { ...model, asked: Option.some(drop) } : settle(model, drop));
                },
                Received: ({ place, files, items, rejected }) => $.evolve({ aim: 'nowhere', log: [...$.model.log, `${describe(place)} gets ${[...files.map(({ path }) => path), ...items.flatMap(Record.values)].toSorted().join(' ')} without ${rejected.join(' ')}`] }),
                Exited: ({ payload }) => $.evolve({ carried: [], aim: 'nowhere', log: [...$.model.log, `${payload.ids.join('+')} left`] }),
                Cancelled: () => $.evolve({ carried: [], aim: 'nowhere', log: [...$.model.log, 'cancelled'] }),
            }),
        Answered: ($, { isAgreed }) => $.set({ ...(isAgreed ? Option.match($.model.asked, { onNone: () => $.model, onSome: (drop) => settle($.model, drop) }) : $.model), asked: Option.none() }),
        Pushed: ($) => $.evolve({ isPushed: true }),
        Withdrawn: ($) => $.evolve({ lists: Record.map($.model.lists, (ids) => ids.filter((id) => !$.model.carried.includes(id))) }),
    },
    view: (h, { lists, spots, asked, carried, log, aim, isPushed }) => {
        const { plane = 'flat', dir = 'ltr', listDir, draws = 'columns', pages = false, asks: _, spots: _spots, ...args } = h.props;
        const grip = (id: string) =>
            h.button
                .attrs({ type: 'button', 'aria-label': `Move ${id}`, [DragDrop.handle]: '' })
                .style({ touchAction: 'none' })
                .children('::');
        const isList = lists['board'] === undefined && draws !== 'links';
        const card = (id: string, style: Html.Style = {}, role: 'group' | 'listitem' = isList ? 'listitem' : 'group') =>
            h.div
                .key(id)
                .attrs({ [DragDrop.item]: id, 'data-carried': carried.includes(id) ? '' : undefined, role, 'aria-label': id })
                .style({ boxSizing: 'border-box', blockSize: '40px', ...(carried.includes(id) && { opacity: '0.4' }), ...style })
                .children(draws === 'plain' ? undefined : grip(id), h.span.children(id));
        const row = (id: string) =>
            draws === 'links'
                ? h.a
                      .key(id)
                      .attrs({ href: '#sheet', [DragDrop.item]: id })
                      .style({ display: 'block', blockSize: '40px' })
                      .children(id)
                : card(id, draws === 'grid' ? { inlineSize: '60px' } : {});
        const column = (name: string) =>
            h.div
                .key(name)
                .attrs({ [DragDrop.zone]: name, [DragDrop.item]: lists['board'] === undefined ? undefined : name, role: isList ? 'list' : 'group', 'aria-label': name, dir: listDir, tabindex: draws === 'plain' ? '0' : undefined, ...(lists['board'] !== undefined && { 'data-column': '' }) })
                .style({ inlineSize: '180px', minBlockSize: '40px', maxBlockSize: '260px', overflow: 'auto', outline: '1px solid', ...(draws === 'grid' && { display: 'flex', flexWrap: 'wrap', alignContent: 'start' }) })
                .children(
                    lists['board'] === undefined ? undefined : h.header.style({ blockSize: '30px' }).children(grip(name), name),
                    (lists[name] ?? []).map(row),
                    carried.length > 0 ? h.button.attrs({ type: 'button', 'aria-label': `End of ${name}`, ...DragDrop.place(DragPlacement.Place.cases.Between.make({ list: name, before: null })) }).children('+') : undefined,
                );
        const rows = (list: string, depth: number): readonly { readonly id: string; readonly depth: number }[] => (lists[list] ?? []).flatMap((id) => [{ id, depth }, ...rows(id, depth + 1)]);
        const tree = () =>
            h.div
                .attrs({ role: 'tree', 'aria-label': 'Layers', [DragDrop.zone]: 'root' })
                .style({ inlineSize: '260px', outline: '1px solid' })
                .children(
                    rows('root', 0).map(({ id, depth }) =>
                        h.div
                            .key(id)
                            .attrs({ role: 'treeitem', 'aria-level': `${depth + 1}`, 'aria-label': id, [DragDrop.item]: id })
                            .style({ blockSize: '30px', paddingInlineStart: `${depth * 24}px` })
                            .children(grip(id), h.span.children(id)),
                    ),
                );
        const surface = (name: string) =>
            h.div
                .attrs({ [DragDrop.zone]: name, role: 'group', 'aria-label': name })
                .style({ position: 'relative', inlineSize: '300px', blockSize: '200px', overflow: 'auto', outline: '1px solid' })
                .children(
                    h.div.style({ inlineSize: '280px', blockSize: '600px' }),
                    Record.toEntries(spots).map(([id, { x, y }]) => card(id, { position: 'absolute', left: `${x}px`, top: `${y}px`, inlineSize: '100px' }, 'group')),
                );
        const boards =
            lists['board'] === undefined
                ? Record.keys(lists).map(column)
                : [
                      h.div
                          .attrs({ [DragDrop.zone]: 'board', 'aria-label': 'board', role: 'group' })
                          .style({ display: 'flex', gap: '20px' })
                          .children((lists['board'] ?? []).map(column)),
                  ];
        const plain = Record.toEntries(args.zones ?? {}).filter(([name]) => !Record.has(lists, name));
        return h.div
            .attr('dir', dir)
            .style(pages ? { blockSize: '3000px' } : {})
            .children(
                h.div.style({ blockSize: isPushed ? '80px' : '0' }),
                h.div
                    .style({ display: 'flex', gap: '40px', alignItems: 'start', padding: '20px', ...planes[plane] })
                    .onMount(DragDrop({ ...args, lists, pending: HashSet.fromIterable(Option.match(asked, { onNone: () => [], onSome: ({ payload }) => payload.ids })) }).pipe(Mount.map((event) => Message.Dragged({ event }))))
                    .children(
                        draws === 'tree' ? tree() : boards,
                        plain.map(([name, { surface: isSurface }]) =>
                            isSurface === undefined
                                ? h.div
                                      .attrs({ [DragDrop.zone]: name, role: 'group', 'aria-label': name })
                                      .style({ inlineSize: '120px', blockSize: '80px', outline: '1px dashed' })
                                      .children(name)
                                : surface(name),
                        ),
                    ),
                h.button.on('click', Message.Answered({ isAgreed: true })).children('Move it'),
                h.button.on('click', Message.Answered({ isAgreed: false })).children('Leave it'),
                h.button.on('click', Message.Pushed()).children('Push down'),
                h.button.on('click', Message.Withdrawn()).children('Withdraw'),
                h.output.attr('aria-label', 'Log').children(log.join(' | ')),
                h.output.attr('aria-label', 'Aim').children(aim),
                h.output.attr('aria-label', 'Lists').children(
                    Record.toEntries(lists)
                        .map(([name, ids]) => `${name}: ${ids.join(' ')}`)
                        .join(' | '),
                ),
                h.output.attr('aria-label', 'Spots').children(
                    Record.toEntries(spots)
                        .map(([id, { x, y }]) => `${id}@${Math.round(x)},${Math.round(y)}`)
                        .join(' '),
                ),
            );
    },
});

const Shelves = Html.component({
    name: 'Shelves',
    model: Schema.Struct({ lists: DragPlacement.Board.fields.lists, closed: Schema.Array(Schema.String), aims: Schema.Record(Schema.String, Schema.String), log: Schema.Array(Schema.String) }),
    message: UiSchema.TaggedEnum({ Dragged: { shelf: Schema.String, event: DragDrop.Event }, Closed: { shelf: Schema.String }, Removed: { id: Schema.String } }),
}).make({
    init: () => ({ closed: [], lists: { library: ['Hall', 'Stair'], film: ['Door'], notes: ['Tag'] }, aims: {}, log: [] }),
    update: {
        Closed: ($, { shelf }) => $.evolve({ closed: [...$.model.closed, shelf] }),
        Removed: ($, { id }) => $.evolve({ lists: Record.map($.model.lists, (ids) => ids.filter((other) => other !== id)) }),
        Dragged: ($, { shelf, event }) =>
            DragDrop.Event.match(event, {
                Lifted: ({ payload }) => $.evolve({ log: [...$.model.log, `${shelf} lifts ${payload.ids.join('+')}`] }),
                Targeted: ({ place }) => $.evolve({ aims: { ...$.model.aims, [shelf]: Option.match(place, { onNone: () => 'nowhere', onSome: describe }) } }),
                Rested: () => $.model,
                Dropped: (drop) => $.evolve({ lists: DragPlacement.apply($.model.lists, drop, { key: String }), log: [...$.model.log, `${shelf} takes ${drop.payload.ids.join('+')} from ${drop.payload.from ?? 'outside'}`] }),
                Received: () => $.model,
                Exited: ({ payload }) => $.evolve({ log: [...$.model.log, `${payload.ids.join('+')} left ${shelf}`] }),
                Cancelled: () => $.evolve({ log: [...$.model.log, `${shelf} cancels`] }),
            }),
    },
    view: (h, { lists, closed, aims, log }) =>
        h.div.children(
            Record.toEntries(lists)
                .filter(([shelf]) => !closed.includes(shelf))
                .map(([shelf, ids]) =>
                    h.section
                        .key(shelf)
                        .style({ padding: '10px' })
                        .onMount(DragDrop({ lists: { [shelf]: ids }, types: Record.fromIterableWith(ids, (id) => [id, 'picture']), zones: { [shelf]: shelf === 'notes' ? {} : { accept: ['picture'] } } }).pipe(Mount.map((event) => ({ _tag: 'Dragged', shelf, event }) as const)))
                        .children(
                            h.div
                                .attrs({ [DragDrop.zone]: shelf, role: 'list', 'aria-label': shelf })
                                .style({ inlineSize: '200px', minBlockSize: '40px', outline: '1px solid' })
                                .children(
                                    ids.map((id) =>
                                        h.div
                                            .key(id)
                                            .attrs({ [DragDrop.item]: id, role: 'listitem', 'aria-label': id })
                                            .style({ blockSize: '40px' })
                                            .children(h.button.attrs({ type: 'button', 'aria-label': `Move ${id}`, [DragDrop.handle]: '' }).children('::'), id),
                                    ),
                                ),
                        ),
                ),
            ['library', 'film'].map((shelf) =>
                h.button
                    .key(`close ${shelf}`)
                    .on('click', { _tag: 'Closed', shelf } as const)
                    .children(`Close ${shelf}`),
            ),
            h.button.on('click', { _tag: 'Removed', id: 'Door' } as const).children('Remove Door'),
            h.output.attr('aria-label', 'Lists').children(
                Record.toEntries(lists)
                    .map(([shelf, ids]) => `${shelf}: ${ids.join(' ')}`)
                    .join(' | '),
            ),
            h.output.attr('aria-label', 'Log').children(log.join(' | ')),
            h.output.attr('aria-label', 'Aim').children(
                Record.toEntries(aims)
                    .map(([shelf, aim]) => `${shelf}: ${aim}`)
                    .join(' | '),
            ),
        ),
});

const TaggedCards = Html.component({ name: 'TaggedCards', model: Schema.Struct({ log: Schema.Array(Schema.String) }), message: UiSchema.TaggedEnum({ Dragged: { by: Schema.String, event: DragDrop.Event } }) }).make({
    init: () => ({ log: [] }),
    update: {
        Dragged: ($, { by, event }) => {
            const added = DragDrop.Event.matchOrElse(event, { Dropped: ({ payload, place }) => [`${by}: ${payload.ids.join('+')} to ${describe(place)}`], Received: ({ files, place }) => [`${by}: ${files.map(({ path }) => path).join(' ')} to ${describe(place)}`] }, () => []);
            return $.evolve({ log: [...$.model.log, ...added] });
        },
    },
    view: (h, { log }) => {
        const mounted = (by: string, lists: (typeof DragPlacement.Board.Type)['lists'], zones: (typeof DragPlacement.Board.Type)['zones'] = {}) => DragDrop({ lists, zones, types: { Plan: 'card', Roof: 'card' } }).pipe(Mount.map((event) => ({ _tag: 'Dragged', by, event }) as const));
        const cards = { Plan: ['wall', 'door'], Roof: ['tile', 'beam'] };
        return h.div.children(
            h.div
                .attr(DragDrop.zone, 'cards')
                .style({ inlineSize: '240px', outline: '1px solid' })
                .onMount(mounted('cards', { cards: Record.keys(cards) }, { cards: { accept: ['card', '.pdf'] } }))
                .children(
                    Record.toEntries(cards).map(([card, tags]) =>
                        h.div
                            .key(card)
                            .attr(DragDrop.item, card)
                            .style({ blockSize: '70px' })
                            .onMount(mounted(card, { tags }))
                            .children(
                                h.header.style({ blockSize: '30px' }).children(card),
                                h.div
                                    .attr(DragDrop.zone, 'tags')
                                    .style({ display: 'flex', gap: '8px' })
                                    .children(tags.map((tag) => h.span.key(tag).attr(DragDrop.item, tag).style({ inlineSize: '80px', blockSize: '30px' }).children(tag))),
                            ),
                    ),
                ),
            h.output.attr('aria-label', 'Log').children(log.join(' | ')),
        );
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const columns = { board: ['Draft', 'Review', 'Issued'], Draft: ['Plan', 'Section', 'Detail'], Review: ['Roof'], Issued: [] };

const board = {
    lists: columns,
    types: { ...Record.fromIterableWith(columns.board, (id) => [id, 'column']), ...Record.fromIterableWith([...columns.Draft, ...columns.Review], (id) => [id, 'card']) },
    zones: { board: { accept: ['column'] }, Draft: { accept: ['card'] }, Review: { accept: ['card'], capacity: 2 }, Issued: { accept: ['card', '.pdf'] } },
};

const outline = { draws: 'tree', lists: { root: ['Walls', 'Doors', 'Notes'], Walls: ['Inner', 'Outer'], Doors: [] }, zones: { root: { indent: 24 } } } as const;

const canvas = { lists: {}, types: { Note: 'card', Out: 'port', In: 'port' }, spots: { Note: { x: 40, y: 40 }, Out: { x: 160, y: 20 }, In: { x: 160, y: 120 } }, zones: { canvas: { surface: { grid: { x: 20, y: 20 } }, onto: ['port'] }, bin: {} } };

const DragDropCases = {
    ...Case.make(DrawingBoard, {
        board: { props: board },
        turned: { props: { ...board, plane: 'turned' } },
        mirrored: { props: { ...board, dir: 'rtl' } },
        asks: { props: { ...board, asks: true } },
        lines: { props: { ...board, zones: { ...board.zones, board: { accept: ['column'], axis: 'inline' } } } },
        links: { props: { draws: 'links', lists: { sheets: ['A1', 'A2', 'A3'] } } },
        long: { props: { draws: 'plain', lists: { Draft: ['Plan'], Review: Array.makeBy(5000, (at) => `R${at + 1}`) } } },
        thirty: { props: { lists: { Draft: ['Plan'], Review: Array.makeBy(30, (at) => `R${at + 1}`) } } },
        intake: { props: { lists: { Draft: ['Plan'], Review: Array.makeBy(30, (at) => `R${at + 1}`) }, zones: { Review: { accept: ['card', '.pdf'] } } } },
        selection: { props: { draws: 'plain', lists: { Draft: ['Plan'], Review: Array.makeBy(5000, (at) => `R${at + 1}`) }, selected: HashSet.fromIterable(Array.makeBy(5000, (at) => `R${at + 1}`)) } },
        grid: { props: { draws: 'grid', lists: { tiles: Array.makeBy(8, (at) => `T${at + 1}`) } } },
        gridMirrored: { props: { draws: 'grid', listDir: 'rtl', lists: { tiles: Array.makeBy(8, (at) => `T${at + 1}`) } } },
        outline: { props: outline },
        outlineTurned: { props: { ...outline, plane: 'turned', dir: 'rtl' } },
        canvas: { props: canvas },
        canvasTurned: { props: { ...canvas, plane: 'turned' } },
        locked: { props: { lists: { sheets: ['Cover', 'A1', 'A2', 'A3'], archive: ['Old'] }, pinned: HashSet.make('Cover'), still: HashSet.make('A2'), selected: HashSet.make('A1', 'A2', 'A3'), rest: Duration.millis(80) } },
        week: { props: { lists: {}, types: { Shift: 'card' }, spots: { Shift: { x: 0, y: 0 } }, zones: { week: { surface: { parts: { x: 7, y: 60 } } } } } },
    } as const),
    ...Case.make(Shelves, { shelves: {} } as const),
    ...Case.make(TaggedCards, { tags: {} } as const),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { DragDropCases };
