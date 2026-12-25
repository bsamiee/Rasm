import { DragImage } from '@rasm/web-interaction/drag/image';
import { Move } from '@rasm/web-interaction/pointer/move';
import { Duration, Effect, MutableRef, Option, Predicate, Record, Schema, Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const planes = { flat: {}, turned: { rotate: '8deg', scale: '0.7' }, zoomed: { zoom: '1.5' } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Lists = Schema.Record(Schema.String, Schema.Array(Schema.String));

const Args = Schema.Struct({ isConfirming: Schema.Boolean, selectedIds: Schema.Array(Schema.String), delay: Schema.optional(Schema.Duration) });

const Carried = UiSchema.TaggedEnum({ Dropped: { id: Schema.String, list: Schema.String } });

const Message = UiSchema.TaggedEnum({ Carried: { event: Carried }, Answered: { isAgreed: Schema.Boolean }, Closed: { list: Schema.String } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const carry = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type> = Stream.succeed(args)): Stream.Stream<typeof Carried.Type> =>
    Stream.unwrap(
        Effect.gen(function* () {
            const images = yield* DragImage.make(node);
            const latest = MutableRef.make(args);
            const draggedId = MutableRef.make('');
            yield* changes.pipe(
                Stream.runForEach((next) => Effect.sync(() => MutableRef.set(latest, next))),
                Effect.forkScoped({ startImmediately: true }),
            );
            const closestMark = ({ x, y }: { readonly x: number; readonly y: number }, mark: 'card' | 'list') => document.elementFromPoint(x, y)?.closest<HTMLElement>(`[data-drag-${mark}]`);
            const cards = () => [MutableRef.get(draggedId), ...MutableRef.get(latest).selectedIds].map((id) => node.querySelector<HTMLElement>(`[data-drag-card="${id}"]`) ?? undefined);
            return Move.stream(node, { threshold: 4, handle: '[data-drag-card]' }).pipe(
                Stream.flatMap((move) =>
                    Move.Event.matchOrElse(
                        move,
                        {
                            Started: (pressed) => {
                                MutableRef.set(draggedId, closestMark(pressed, 'card')?.dataset['dragCard'] ?? '');
                                images.lift(cards().filter(Predicate.isNotUndefined), pressed);
                                return Stream.empty;
                            },
                            Moved: (moved) => {
                                images.follow(moved, 'pointer');
                                return Stream.empty;
                            },
                            Ended: (ended) => {
                                images.land(() => (MutableRef.get(latest).isConfirming ? Option.none() : Option.some(cards())));
                                const dropped = Effect.succeed(Carried.Dropped({ id: MutableRef.get(draggedId), list: closestMark(ended, 'list')?.dataset['dragList'] ?? '' }));
                                return Stream.fromEffect(args.delay === undefined ? dropped : Effect.delay(dropped, args.delay));
                            },
                        },
                        () => Stream.empty,
                    ),
                ),
            );
        }),
    );

const moveTo = (lists: typeof Lists.Type, { id, list }: typeof Carried.cases.Dropped.Type): typeof Lists.Type => Record.map(lists, (ids, name) => [...ids.filter((draggedId) => draggedId !== id), ...(name === list ? [id] : [])]);

const Carry = Mount.makeStream('Carry', { args: Args }, carry);

// --- [FIXTURES] ------------------------------------------------------------------------

const CardBoard = Html.component({
    name: 'CardBoard',
    props: Schema.Struct({ plane: Schema.Literals(['flat', 'turned', 'zoomed']), layout: Schema.Literals(['list', 'table', 'grid', 'chip', 'form']), confirms: Schema.Boolean, selectedIds: Schema.optional(Schema.Array(Schema.String)), hiddenId: Schema.optional(Schema.String), delay: Schema.optional(Schema.Duration) }),
    model: Schema.Struct({ lists: Lists, pendingDrop: Schema.Option(Carried.cases.Dropped) }),
    message: Message,
}).make({
    init: () => ({ lists: { Draft: ['Plan', 'Section', 'Detail', 'Schedule', 'Survey', 'Roof', 'Stair'], Review: ['Site'] }, pendingDrop: Option.none() }),
    update: {
        Carried: ($, { event }) => ($.props.confirms ? $.evolve({ pendingDrop: Option.some(event) }) : $.evolve({ lists: moveTo($.model.lists, event) })),
        Answered: ($, { isAgreed }) => $.set({ pendingDrop: Option.none(), lists: Option.match(isAgreed ? $.model.pendingDrop : Option.none(), { onNone: () => $.model.lists, onSome: (pendingDrop) => moveTo($.model.lists, pendingDrop) }) }),
        Closed: ($, { list }) => $.evolve({ lists: Record.remove($.model.lists, list) }),
    },
    view: (h, { lists, pendingDrop }) => {
        const { plane, layout, selectedIds = [], hiddenId, delay } = h.props;
        const card = (id: string) => ({ 'data-drag-card': id, 'aria-label': id });
        const bounds = { userSelect: 'none', blockSize: '120px', inlineSize: '200px', overflow: 'auto', margin: '0', padding: '0', outline: '1px solid' } as const;
        const rows = {
            list: (id: string) =>
                h.div
                    .key(id)
                    .attrs(card(id))
                    .style({ display: id === hiddenId ? 'none' : undefined, blockSize: '30.5px', margin: '4px', padding: '2px 7px', border: '1.5px solid' })
                    .children(id),
            chip: (id: string) =>
                h.div
                    .key(id)
                    .attrs(card(id))
                    .style({ blockSize: '30px' })
                    .children(
                        id,
                        h.div
                            .attrs({ [DragImage.preview]: '', hidden: '' })
                            .style({ inlineSize: '50px', blockSize: '20px' })
                            .children(id),
                    ),
            form: (id: string) =>
                h.div
                    .key(id)
                    .attrs(card(id))
                    .children(
                        id,
                        h.input.attrs({ 'aria-label': `Name of ${id}`, id: `name-${id}` }),
                        h.input.attrs({ 'aria-label': `A1 for ${id}`, type: 'radio', name: `sheet-${id}`, value: 'A1' }),
                        h.input.attrs({ 'aria-label': `A2 for ${id}`, type: 'radio', name: `sheet-${id}`, value: 'A2' }),
                        h.select.attr('aria-label', `State of ${id}`).children(h.option.children('Draft'), h.option.children('Issued')),
                        h.canvas.attrs({ width: '4', height: '4' }),
                        h.pre.attr('tabindex', '0').style({ blockSize: '20px', overflow: 'auto' }).children('one\ntwo\nthree\nfour\nfive'),
                    ),
            table: (id: string) =>
                h.tr
                    .key(id)
                    .attrs(card(id))
                    .children(h.td.style({ padding: '3px 9px' }).children(id), h.td.children('A1'), h.td.children('1:50')),
            grid: (id: string) => h.div.key(id).attrs(card(id)).style({ display: 'grid', gridColumn: '1 / -1', gridTemplateColumns: 'subgrid', border: '1px solid' }).children(h.span.children(id), h.span.children('A1'), h.span.children('1:50')),
        };
        const drawList = (name: string, ids: readonly string[]) => {
            const list = h.div.key(name).attrs({ 'data-drag-list': name, 'aria-label': name, role: 'group', tabindex: '0' }).style(bounds);
            const layouts = {
                list: () => list.children(ids.map(rows.list)),
                chip: () => list.children(ids.map(rows.chip)),
                form: () => list.children(ids.map(rows.form)),
                table: () => list.children(h.table.style({ borderSpacing: '6px' }).children(h.tbody.children(ids.map(rows.table)))),
                grid: () => list.style({ ...bounds, display: 'grid', gridTemplateColumns: 'auto 1fr auto', gap: '5px 11px', alignContent: 'start' }).children(ids.map(rows.grid)),
            };
            return layouts[layout]();
        };
        return h.div.children(
            h.div
                .style({ display: 'flex', gap: '40px', padding: '20px', transformOrigin: '0 0', ...planes[plane] })
                .onMount(Carry({ isConfirming: Option.isSome(pendingDrop), selectedIds, delay }).pipe(Mount.map((event) => Message.Carried({ event }))))
                .children(Record.toEntries(lists).map(([name, ids]) => drawList(name, ids))),
            h.button.on('click', Message.Answered({ isAgreed: true })).children('Move it'),
            h.button.on('click', Message.Answered({ isAgreed: false })).children('Leave it'),
            h.button.on('click', Message.Closed({ list: 'Draft' })).children('Close Draft'),
        );
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const flat = { plane: 'flat', layout: 'list', confirms: false } as const;

const DragImageCases = Case.make(CardBoard, {
    flat: { props: flat },
    turned: { props: { ...flat, plane: 'turned' } },
    zoomed: { props: { ...flat, plane: 'zoomed' } },
    table: { props: { ...flat, layout: 'table' } },
    grid: { props: { ...flat, layout: 'grid', plane: 'turned' } },
    chip: { props: { ...flat, layout: 'chip', plane: 'turned' } },
    form: { props: { ...flat, layout: 'form' } },
    confirms: { props: { ...flat, confirms: true } },
    confirmsLate: { props: { ...flat, confirms: true, delay: Duration.millis(200) } },
    several: { props: { ...flat, selectedIds: ['Detail', 'Schedule'], hiddenId: 'Detail' } },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { DragImageCases };
