import { Array, Data, Duration, Effect, Equal, Option, Record, Schema, Stream, Struct } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Placement } from '#/drag/placement';
import { Move } from '#/pointer/move';
import { EdgeScroll } from '#/scroll/edge';
import { track } from '#/track';
import { withLatest } from '#/with-latest';

// --- [VALUES] --------------------------------------------------------------------------

const item = 'data-transfer-item';

const handle = 'data-transfer-handle';

const place = 'data-transfer-place';

const zone = 'data-transfer-zone';

const controls = `:is(button, a[href], input, select, textarea, label, summary, [contenteditable]:not([contenteditable="false"])):not([${handle}])`;

const arrows: Record.ReadonlyRecord<string, { readonly block: number; readonly inline: number }> = { ArrowUp: { block: -1, inline: 0 }, ArrowDown: { block: 1, inline: 0 }, ArrowLeft: { block: 0, inline: -1 }, ArrowRight: { block: 0, inline: 1 } };

const outside = Placement.Target.cases.Outside.make({});

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({ ...Placement.Region.fields, axis: Schema.optional(Schema.Literals(['inline', 'block'])), hold: Schema.optional(Schema.Duration), disabled: Schema.optional(Schema.Boolean) });

const Event = UiSchema.TaggedEnum({ Lifted: { payload: Placement.Payload, target: Placement.Target, by: Schema.Literals(['pointer', 'key']) }, Hovered: Struct.pick(Placement.fields, ['target', 'effect']), Dropped: Placement.fields, Cancelled: {} });

interface Point {
    readonly x: number;
    readonly y: number;
}

interface Drag {
    readonly id: string;
    readonly payload: typeof Placement.Payload.Type;
    readonly origin: Point;
}

type Turn = Data.TaggedEnum<{ readonly Idle: Record<never, never>; readonly Lifted: { readonly id: string; readonly payload: typeof Placement.Payload.Type; readonly target: typeof Placement.Target.Type }; readonly Placed: { readonly id: string; readonly mark: string; readonly index: number } }>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const Turn = Data.taggedEnum<Turn>();

// --- [ELEMENTS]

const treeOf = (node: Element) => {
    const root = node.getRootNode();
    return root instanceof ShadowRoot ? root : node.ownerDocument;
};

const ancestors = (element: Element): readonly Element[] =>
    Array.unfold(
        Option.some(element),
        Option.map((at) => {
            const root = at.getRootNode();
            return [at, Option.fromNullOr(at.parentElement ?? (root instanceof ShadowRoot ? root.host : null))] as const;
        }),
    );

const scrolled = (element: Element): Point => ancestors(element).reduce(({ x, y }, { scrollLeft, scrollTop }) => ({ x: x + scrollLeft, y: y + scrollTop }), { x: 0, y: 0 });

const itemOf = (element: Element | null | undefined) => Option.fromNullishOr(element?.closest(`[${item}]`)?.getAttribute(item));

const elementOf = (node: Element, id: string) => node.querySelector<HTMLElement>(`[${item}="${CSS.escape(id)}"]`);

const marks = (node: Element, id: string, mark: string) => Array.fromIterable(node.querySelectorAll<HTMLElement>(`[${mark}]`)).filter((element) => Option.contains(itemOf(element), id));

// --- [POINTER]

const under = (node: Element, { x, y }: Point, { ids }: typeof Placement.Payload.Type): Element =>
    treeOf(node)
        .elementsFromPoint(x, y)
        .find((hit) => !ancestors(hit).some((element) => ids.includes(element.getAttribute(item) ?? ''))) ?? node;

const landing = (node: Element, region: typeof Args.Type, payload: typeof Placement.Payload.Type, point: Point): typeof Placement.Target.Type =>
    Array.findFirst(ancestors(under(node, point, payload)), (element) => {
        const places = Array.fromIterable(element.querySelectorAll(`[${item}]`)).flatMap((held) => (held.closest(`[${zone}]`) === element ? [{ id: held.getAttribute(item) ?? '', rect: held.getBoundingClientRect() }] : []));
        return Array.findFirst(region.zones, ({ id }) => id === element.getAttribute(zone)).pipe(Option.flatMap((found) => Placement.locate(region, payload, found, places, { point, bounds: element.getBoundingClientRect(), rtl: element.matches(':dir(rtl)') })));
    }).pipe(Option.getOrElse(() => outside));

const lift = (node: Element, region: typeof Args.Type, point: Point): Option.Option<Drag> =>
    Option.gen(function* () {
        const element = yield* Option.fromNullishOr(treeOf(node).elementFromPoint(point.x, point.y)?.closest(`[${item}]`));
        const id = element.getAttribute(item) ?? '';
        const payload = yield* Placement.payload(region, id);
        const at = scrolled(element);
        return { id, payload, origin: { x: point.x + at.x, y: point.y + at.y } };
    });

const follow = (node: Element, { id, payload, origin }: Drag, point?: Point) => {
    const at = scrolled(elementOf(node, id) ?? node);
    payload.ids.forEach((moving) => {
        const style = elementOf(node, moving)?.style;
        style?.setProperty('--transfer-x', point === undefined ? null : `${point.x + at.x - origin.x}px`);
        style?.setProperty('--transfer-y', point === undefined ? null : `${point.y + at.y - origin.y}px`);
    });
};

const drags = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type>): Stream.Stream<typeof Event.Type> => {
    const options = ({ hold = Duration.millis(250), disabled }: typeof Args.Type) => ({ threshold: 4, handle: `[${item}]`, ignore: controls, hold, disabled });
    const effectOf = ({ alt }: { readonly alt: boolean }) => (alt ? 'copy' : 'move');
    return withLatest(args, changes, Move.stream(node, options(args), Stream.map(changes, options))).pipe(
        Stream.mapAccum(
            () => Option.none<Drag>(),
            (held, [move, now]) => {
                const drag = Move.Event.guards.Started(move) ? lift(node, now, move) : held;
                return [drag, Option.toArray(Option.map(drag, (moving) => ({ drag: moving, move, now })))] as const;
            },
        ),
        Stream.switchMap(({ drag, move, now }) => {
            const { payload } = drag;
            const settle = (event: typeof Event.Type) => {
                follow(node, drag);
                return Stream.succeed([event]);
            };
            return Move.Event.matchOrElse(
                move,
                {
                    Moved: (moved) =>
                        EdgeScroll.stream(under(node, moved, payload), Stream.succeed(Struct.pick(moved, ['x', 'y']))).pipe(
                            Stream.map((point) => {
                                follow(node, drag, point);
                                return [Event.Hovered({ target: landing(node, now, payload, point), effect: effectOf(moved) })];
                            }),
                        ),
                    Ended: (ended) => {
                        const target = landing(node, now, payload, ended);
                        return settle(Placement.Target.guards.Outside(target) ? Event.Cancelled() : Event.Dropped({ payload, target, effect: effectOf(ended) }));
                    },
                    Cancelled: () => settle(Event.Cancelled()),
                },
                () => Stream.succeed([]),
            ).pipe(Stream.map((events) => ({ payload, events })));
        }),
        Stream.mapAccum(
            () => Option.none<typeof Placement.Payload.Type>(),
            (lifted, { payload, events }) => [Option.some(payload), [...(Option.exists(lifted, (last) => last === payload) ? [] : [Event.Lifted({ payload, target: outside, by: 'pointer' })]), ...events]] as const,
        ),
        Stream.changes,
        Stream.ensuring(
            Effect.sync(() =>
                node.querySelectorAll<HTMLElement>(`[${item}]`).forEach(({ style }) => {
                    style.removeProperty('--transfer-x');
                    style.removeProperty('--transfer-y');
                }),
            ),
        ),
    );
};

// --- [KEYS]

const cancel = { state: Turn.Idle(), emit: [Event.Cancelled()], take: true };

const lifts = (node: Element, args: typeof Args.Type, id: string) =>
    Placement.payload(args, id).pipe(
        Option.map((payload) => {
            const target = Placement.origin(args, payload, id);
            marks(node, id, handle)[0]?.focus();
            return { state: Turn.Lifted({ id, payload, target }), emit: [Event.Lifted({ payload, target, by: 'key' })], take: true };
        }),
        Option.getOrUndefined,
    );

const drops = ({ id, payload, target }: Extract<Turn, { readonly _tag: 'Lifted' }>, { lists }: typeof Args.Type, onto: string, { altKey }: MouseEvent) => {
    const container = Record.findFirst(lists, (ids) => ids.includes(onto)).pipe(Option.match({ onNone: () => payload.source, onSome: ([found]) => found }));
    const chosen = payload.ids.includes(onto) ? target : Placement.Target.cases.Between.make({ container, before: onto });
    return { state: Turn.Placed({ id, mark: handle, index: 0 }), emit: [Event.Dropped({ payload, target: chosen, effect: altKey ? 'copy' : 'move' })], take: true, after: '1 second' as const };
};

const press = (node: Element, turn: Turn, event: MouseEvent, args: typeof Args.Type) => {
    const hit = event.composedPath().find((element) => element instanceof Element);
    const button = hit?.closest(`[${place}], [${handle}]`);
    const id = Option.getOrUndefined(itemOf(button));
    const jump = (from: string) => ({ state: Turn.Placed({ id: from, mark: place, index: marks(node, from, place).findIndex((element) => element.isSameNode(button ?? null)) }), after: '1 second' as const });
    const grip = (from: string) => (Turn.$is('Lifted')(turn) ? drops(turn, args, from, event) : lifts(node, args, from));
    const act = button?.hasAttribute(place) === true ? jump : grip;
    return id === undefined || args.disabled === true ? undefined : act(id);
};

const steer = (node: Element, turn: Extract<Turn, { readonly _tag: 'Lifted' }>, { key, altKey }: KeyboardEvent, args: typeof Args.Type) => {
    const sign = node.matches(':dir(rtl)') ? -1 : 1;
    const moved = Option.map(Record.get(arrows, key), ({ block, inline }) => {
        const target = Placement.step(args, turn, args.axis === 'inline' ? { along: inline * sign, across: block } : { along: block, across: inline * sign });
        return { state: Turn.Lifted({ ...turn, target }), emit: Equal.equals(target, turn.target) ? [] : [Event.Hovered({ target, effect: altKey ? 'copy' : 'move' })], take: true };
    });
    return key === 'Escape' ? cancel : Option.getOrUndefined(moved);
};

const restore = (node: Element, turn: Turn) => {
    const { activeElement } = treeOf(node);
    const holder = Turn.$match(turn, { Idle: () => undefined, Lifted: ({ id }) => marks(node, id, handle)[0], Placed: ({ id, mark, index }) => marks(node, id, mark)[index] });
    (activeElement === null || activeElement === node.ownerDocument.body ? holder : undefined)?.focus();
};

const keys = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type>): Stream.Stream<typeof Event.Type> => {
    const isLifted = Turn.$is('Lifted');
    const onHandle = (event: globalThis.Event) => event.composedPath().some((element) => element instanceof Element && element.hasAttribute(handle) && node.contains(element));
    return track<typeof Args.Type, Turn, typeof Event.Type>(
        {
            initial: Turn.Idle(),
            listeners: [
                [node, { click: (turn, event, now) => press(node, turn, event, now) }, { capture: true }],
                [
                    node.ownerDocument.defaultView ?? globalThis.window,
                    {
                        pointerdown: (turn, event) => {
                            const ended = isLifted(turn) ? { ...cancel, take: false } : { state: Turn.Idle() };
                            return Turn.$is('Idle')(turn) || onHandle(event) ? undefined : ended;
                        },
                        keydown: (turn, event, now) => {
                            const again = event.repeat && event.key === 'Enter' && onHandle(event) ? { state: turn, take: true } : undefined;
                            return isLifted(turn) && event.composedPath().includes(node) ? (again ?? steer(node, turn, event, now)) : again;
                        },
                    },
                    { capture: true },
                ],
                [node, { focusout: (turn, { relatedTarget }) => (isLifted(turn) && relatedTarget instanceof Node && !node.contains(relatedTarget) ? { ...cancel, take: false } : undefined) }],
            ],
            elapsed: (turn) => (Turn.$is('Placed')(turn) ? { state: Turn.Idle() } : undefined),
            flushed: (turn, { disabled }) => {
                restore(node, turn);
                return isLifted(turn) && disabled === true ? cancel : undefined;
            },
        },
        args,
        changes,
    );
};

const stream = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type> = Stream.succeed(args)): Stream.Stream<typeof Event.Type> => Stream.merge(drags(node, args, changes), keys(node, args, changes));

const Transfer = Object.assign(Mount.makeStream('Transfer', { args: Args }, stream), { Args, Event, stream, item, handle, place, zone });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Transfer };
