import { detectPlatform } from '@tanstack/hotkeys';
import { Array, Data, Duration, Effect, Equal, FiberHandle, Function, HashSet, MutableRef, Number, Option, Order, Queue, Record, Result, Schema, Stream, Struct } from 'effect';
import { Mount, Renderer, UiSchema } from 'effect/ui';
import { ancestors } from '#/ancestors';
import { Boxes } from '#/boxes';
import { CoordinateSpace } from '#/coordinate-space';
import { ExternalDrop } from '#/drag/external';
import { DragImage } from '#/drag/image';
import { DragPlacement } from '#/drag/placement';
import { readFinalLayout } from '#/final-layout';
import { Move } from '#/pointer/move';
import { EdgeScroll } from '#/scroll/edge';
import { track } from '#/track';

// --- [VALUES] --------------------------------------------------------------------------

const item = 'data-drag-drop-item';

const handle = 'data-drag-drop-handle';

const zone = 'data-drag-drop-zone';

const target = 'data-drag-drop-place';

const controls = `[${item}] :is(button, a[href], input, select, textarea, label, summary, [contenteditable]:not([contenteditable="false"])):not([${handle}], [${item}])`;

const arrows: Record.ReadonlyRecord<string, { readonly inline: number; readonly block: number }> = { ArrowUp: { inline: 0, block: -1 }, ArrowDown: { inline: 0, block: 1 }, ArrowLeft: { inline: -1, block: 0 }, ArrowRight: { inline: 1, block: 0 } };

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({
    ...DragPlacement.Board.fields,
    hold: Schema.optional(Schema.Duration),
    rest: Schema.optional(Schema.Duration),
    pending: Schema.optional(Schema.HashSet(Schema.String)),
    scroll: Schema.optional(EdgeScroll.Options),
    ...Struct.pick(ExternalDrop.Args.fields, ['directories', 'multiple']),
    disabled: Schema.optional(Schema.Boolean),
});

const Event = UiSchema.TaggedEnum({
    Lifted: { payload: DragPlacement.Payload, by: Schema.Literals(['pointer', 'keyboard']) },
    Targeted: { payload: DragPlacement.Payload, place: Schema.Option(DragPlacement.Place), refusal: Schema.Option(DragPlacement.Refusal), operation: DragPlacement.Operation },
    Rested: { place: DragPlacement.Place },
    Dropped: { payload: DragPlacement.Payload, place: DragPlacement.Place, operation: DragPlacement.Operation },
    Received: { place: DragPlacement.Place, operation: DragPlacement.Operation, ...ExternalDrop.Received.fields },
    Exited: { payload: DragPlacement.Payload, operation: DragPlacement.Operation },
    Cancelled: {},
});

const PlaceJson = Schema.fromJsonString(DragPlacement.Place);

type Payload = typeof DragPlacement.Payload.Type;

type Place = typeof DragPlacement.Place.Type;

type Operation = typeof DragPlacement.Operation.Type;

interface Point {
    readonly x: number;
    readonly y: number;
}

interface Keys {
    readonly alt: boolean;
    readonly ctrl: boolean;
    readonly meta: boolean;
    readonly shift: boolean;
}

interface Host {
    readonly node: HTMLElement;
    readonly args: () => typeof Args.Type;
    readonly emit: (event: typeof Event.Type, onTaken?: () => void) => void;
    readonly spaceOf: (element: HTMLElement) => CoordinateSpace;
    readonly rowsOf: (area: HTMLElement) => readonly HTMLElement[];
}

interface Page {
    readonly hosts: readonly Host[];
    readonly holder?: Host | undefined;
    readonly native?: { readonly host: Host; readonly payload: Payload } | undefined;
}

interface Aim {
    readonly host: Host;
    readonly place: Option.Option<Place>;
    readonly refusal: Option.Option<typeof DragPlacement.Refusal.Type>;
    readonly operation: Operation;
}

interface Grip {
    readonly payload: Payload;
    readonly from: Point;
    readonly box: { readonly left: number; readonly top: number; readonly right: number; readonly bottom: number };
    readonly size: { readonly width: number; readonly height: number };
}

interface Drag extends Grip, Aim {
    readonly position: Point;
    readonly imageIds: readonly string[];
}

type Turn = Data.TaggedEnum<{ readonly Idle: Record<never, never>; readonly Lifted: { readonly payload: Payload } & Aim; readonly Pulled: Record<never, never>; readonly Placed: { readonly host: Host; readonly id: string } }>;

type Lifted = Extract<Turn, { readonly _tag: 'Lifted' }>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const Turn = Data.taggedEnum<Turn>();

const isLifted = Turn.$is('Lifted');

const nowhere = { place: Option.none(), refusal: Option.none() };

const rulesOf = Function.memoize(DragPlacement.of);

const keysOf = ({ altKey, ctrlKey, metaKey, shiftKey }: { readonly altKey: boolean; readonly ctrlKey: boolean; readonly metaKey: boolean; readonly shiftKey: boolean }): Keys => ({ alt: altKey, ctrl: ctrlKey, meta: metaKey, shift: shiftKey });

const operationOf = (source: Host, payload: Payload, { alt, ctrl, meta, shift }: Keys): Operation => {
    const offered = rulesOf(source.args()).operations(payload);
    const [copies, moves, links] = detectPlatform() === 'mac' ? [alt, meta, ctrl] : [ctrl, shift, alt];
    const [requested] = [...(copies ? ['copy'] : []), ...(links ? ['link'] : []), ...(moves ? ['move'] : [])];
    return offered.find((operation) => operation === requested) ?? offered[0] ?? 'move';
};

const containerOf = DragPlacement.Place.match({ Between: ({ list }) => list, On: ({ id }) => id, At: ({ id }) => id });

const middleOf = ({ left, top, right, bottom }: Grip['box']): Point => ({ x: (left + right) / 2, y: (top + bottom) / 2 });

// --- [PAGE]

const pages = new WeakMap<Document, MutableRef.MutableRef<Page>>();

const pageOf = ({ ownerDocument }: Element): MutableRef.MutableRef<Page> => pages.getOrInsertComputed(ownerDocument, () => MutableRef.make<Page>({ hosts: [] }));

const hostsOf = (host: Host): readonly Host[] =>
    MutableRef.get(pageOf(host.node))
        .hosts.filter((other) => other === host || other.args().disabled !== true)
        .toSorted((one, other) => ((one.node.compareDocumentPosition(other.node) & Node.DOCUMENT_POSITION_PRECEDING) === 0 ? -1 : 1));

const ownerOf = (element: Element, mark: string): Host | undefined => {
    const { hosts } = MutableRef.get(pageOf(element));
    return Option.getOrUndefined(Array.findFirst(ancestors(element).slice(mark === zone ? 0 : 1), (above) => Option.fromUndefinedOr(hosts.find(({ node }) => node === above))));
};

const query = ({ node }: Host, mark: string, root: Element = node): readonly HTMLElement[] => {
    const inner = MutableRef.get(pageOf(node)).hosts.filter((other) => other.node !== node && node.contains(other.node));
    const itself = mark === zone && root === node && node.hasAttribute(zone) ? [node] : [];
    return [...itself, ...Array.fromIterable(root.querySelectorAll<HTMLElement>(`[${mark}]`)).filter((element) => !inner.some((other) => (mark === zone || other.node !== element) && other.node.contains(element)))];
};

const claim = (host: Host): void => {
    MutableRef.update(pageOf(host.node), (page) => ({ ...page, holder: host }));
};

const release = (host: Host): void => {
    MutableRef.update(pageOf(host.node), (page) => (page.holder === host ? { ...page, holder: undefined } : page));
};

const tell = (payload: Payload, next: Aim, last?: Aim): void => {
    const isSame = last?.host === next.host && Equal.equals(Struct.pick(last, ['place', 'refusal', 'operation']), Struct.pick(next, ['place', 'refusal', 'operation']));
    const previousHost = last === undefined || last.host === next.host ? undefined : last.host;
    previousHost?.emit(Event.Targeted({ payload, ...nowhere, operation: next.operation }));
    (isSame ? undefined : next.host)?.emit(Event.Targeted({ payload, ...Struct.pick(next, ['place', 'refusal', 'operation']) }));
};

const finish = (source: Host, payload: Payload, { host, operation }: Aim, place: Option.Option<Place>, onTaken?: () => void): void => {
    const ended = Option.match(place, { onNone: () => Event.Cancelled(), onSome: () => Event.Exited({ payload, operation }) });
    Option.map(place, (destination) => host.emit(Event.Dropped({ payload, place: destination, operation }), onTaken));
    (host !== source && Option.isNone(place) ? host : undefined)?.emit(Event.Targeted({ payload, ...nowhere, operation }));
    (host === source && Option.isSome(place) ? undefined : source)?.emit(ended);
};

// --- [ELEMENTS]

const rootOf = (node: Element) => {
    const root = node.getRootNode();
    return root instanceof ShadowRoot ? root : node.ownerDocument;
};

const idOf = (element: Element | null | undefined) => element?.closest(`[${item}]`)?.getAttribute(item) ?? undefined;

const elementOf = (host: Host, mark: string, id: string): HTMLElement | undefined => query(host, mark).find((element) => element.getAttribute(mark) === id);

const handleOf = (host: Host, id: string): HTMLElement | undefined => {
    const row = elementOf(host, item, id);
    return row === undefined ? undefined : [row, ...query(host, handle, row)].find((element) => element.hasAttribute(handle) && idOf(element) === id);
};

const elementsIn = (host: Host) => {
    const [items, zones] = [item, zone].map(
        (mark) =>
            new Map(
                query(host, mark)
                    .map((element) => [element.getAttribute(mark) ?? '', element] as const)
                    .toReversed(),
            ),
    );
    const areaOf = (id: string) => zones?.get(id) ?? items?.get(id);
    return {
        areaOf,
        elementAt: (place: Place): HTMLElement | undefined =>
            DragPlacement.Place.match(place, {
                Between: ({ list, before }) => {
                    const area = areaOf(list);
                    return before === null ? ((area === undefined ? undefined : query(host, item, area).at(-1)) ?? area) : items?.get(before);
                },
                On: ({ id }) => areaOf(id),
                At: ({ id }) => areaOf(id),
            }),
    };
};

// --- [LOCATING]

const lineOf = (area: Element, row?: Element) => {
    const { display, flexDirection, gridAutoFlow, gridTemplateColumns } = getComputedStyle(row?.parentElement ?? area);
    const isFlex = display.endsWith('flex');
    const isGrid = display.endsWith('grid') && (gridAutoFlow.startsWith('column') || gridTemplateColumns.split(' ').length > 1);
    const isBeside = row !== undefined && getComputedStyle(row).display.startsWith('inline');
    return { axis: isGrid || isBeside || (isFlex && flexDirection.startsWith('row')) ? 'inline' : 'block', isReversed: isFlex && flexDirection.endsWith('reverse') } as const;
};

const areaOf = (host: Host, area: HTMLElement, hits: readonly Element[], point: Point, { payload, from, box, size }: Grip) => {
    const map = host.spaceOf(area).fromClient();
    const aimed = map.transformPoint(point);
    const middle = middleOf(box);
    const boxAt = (center: Point, { width, height }: Grip['size']) => {
        const { x, y } = map.transformPoint(center);
        return { left: x - width / 2, top: y - height / 2, right: x + width / 2, bottom: y + height / 2 };
    };
    const boxOf = (element: HTMLElement) => boxAt(middleOf(element.getBoundingClientRect()), { width: element.offsetWidth, height: element.offsetHeight });
    const rtl = getComputedStyle(area).direction === 'rtl';
    const rows = host.rowsOf(area);
    const known = new Set<Element>(rows);
    return {
        zone: area.getAttribute(zone) ?? '',
        rows: rows.map((row) => ({
            id: row.getAttribute(item) ?? '',
            rect: () => {
                const whole = boxOf(row);
                const top = Number.ReducerMin.combineAll([zone, item].flatMap((mark) => query(host, mark, row).slice(0, 1)).map((element) => boxOf(element).top));
                return top > whole.top && top < whole.bottom ? { ...whole, bottom: top } : whole;
            },
        })),
        under: Option.fromNullishOr(hits.find((hit) => known.has(hit))?.getAttribute(item)),
        box: { left: 0, top: 0, right: area.clientWidth, bottom: area.clientHeight },
        rtl,
        line: lineOf(area, rows[0]),
        point: aimed,
        isUnderPointer: hits.includes(area),
        held: { id: payload.held ?? '', rect: boxAt({ x: middle.x + point.x - from.x, y: middle.y + point.y - from.y }, size) },
        travel: (aimed.x - map.transformPoint(from).x) * (rtl ? -1 : 1),
        scroll: { x: area.scrollLeft, y: area.scrollTop },
        extent: { x: area.scrollWidth, y: area.scrollHeight },
    };
};

const isCarried = ({ node }: Host, { ids }: Payload, element: Element): boolean => ancestors(element).some((above) => ids.includes(above.getAttribute(item) ?? '') && node.contains(above));

const hitsIn = ({ node }: Host, source: Host, payload: Payload, { x, y }: Point): readonly Element[] => {
    const hit = rootOf(node)
        .elementsFromPoint(x, y)
        .find((element) => node.contains(element) && !isCarried(source, payload, element));
    return hit === undefined ? [] : ancestors(hit);
};

const drawnAreas = (host: Host) => {
    const { lists, zones = {} } = host.args();
    return query(host, zone)
        .map((element) => ({ element, place: DragPlacement.Place.cases.On.make({ id: element.getAttribute(zone) ?? '', side: 'center' }) }))
        .filter(({ place: { id } }) => !Record.has(lists, id) && !Record.has(zones, id));
};

const distanceTo =
    ({ x, y }: Point) =>
    ({ left, top, right, bottom }: Grip['box']): number =>
        Math.hypot(Math.max(left - x, 0, x - right), Math.max(top - y, 0, y - bottom));

const drawnOrigin = (host: Host, id: string): Option.Option<Place> =>
    Option.flatMap(Option.fromUndefinedOr(elementOf(host, item, id)), (row) => {
        const { left, top, right } = row.getBoundingClientRect();
        const x = getComputedStyle(row).direction === 'rtl' ? right - 1 : left + 1;
        const corner = { left: x, top: top + 1, right: x, bottom: top + 1 };
        return Option.map(
            Array.findFirst(drawnAreas(host), ({ element }) => Boxes.intersects(corner, element.getBoundingClientRect())),
            ({ place }) => place,
        );
    });

const startOf = (host: Host, hovered: Place, held: Grip['box']): Place => {
    const areas = drawnAreas(host).map(({ element, place }) => ({ element, place, box: element.getBoundingClientRect() }));
    return Option.match(
        Array.findFirst(areas, ({ place }) => Equal.equals(place, hovered)),
        {
            onNone: () => hovered,
            onSome: (area) => {
                const { width, height } = area.box;
                const inset = Math.min(held.right - held.left, width) / 2;
                const start = { x: getComputedStyle(area.element).direction === 'rtl' ? held.right - inset : held.left + inset, y: held.top + Math.min(held.bottom - held.top, height) / 2 };
                const isAlike = ({ box }: typeof area) => Math.abs(box.width - width) < 1 && Math.abs(box.height - height) < 1;
                return Array.min(
                    [area, ...areas.filter(isAlike)],
                    Order.mapInput(Number.Order, ({ box }: typeof area) => distanceTo(start)(box)),
                ).place;
            },
        },
    );
};

const locate = (source: Host, grip: Grip, point: Point, operation: Operation): Aim => {
    const { payload, from, box } = grip;
    const offsetX = point.x - from.x;
    const offsetY = point.y - from.y;
    const reach = { left: box.left + offsetX, top: box.top + offsetY, right: box.right + offsetX, bottom: box.bottom + offsetY };
    const locations = readFinalLayout(source.node.ownerDocument.documentElement, () => {
        const hovered = hostsOf(source).map((host) => {
            const hits = hitsIn(host, source, payload, point);
            return { host, hits, zones: hits.filter((element) => element instanceof HTMLElement).filter((element) => element.hasAttribute(zone) && ownerOf(element, zone) === host) };
        });
        const inner = hovered.findLast(({ zones }) => zones.length > 0)?.zones[0];
        const nearby = hovered
            .flatMap(({ host, hits }) => query(host, zone).map((element) => ({ host, hits, element, box: element.getBoundingClientRect() })))
            .filter(({ element, box: area }) => Boxes.intersects(area, reach) && !hovered.some(({ zones }) => zones.includes(element)) && (inner === undefined || inner.contains(element)) && !isCarried(source, payload, element))
            .toSorted(Order.mapInput(Number.Order, ({ box: area }: { readonly box: Grip['box'] }) => distanceTo(point)(area)))
            .slice(0, 1);
        const candidates = [...hovered.toReversed().flatMap(({ host, hits, zones }) => (zones.length > 0 ? [{ host, hits, elements: zones }] : [])), ...nearby.map(({ host, hits, element }) => ({ host, hits, elements: [element] }))];
        const isSingleHost = candidates.every(({ host }) => host === candidates[0]?.host);
        const searches = isSingleHost ? candidates.slice(0, 1).map(({ host, hits }) => ({ host, hits, elements: candidates.flatMap(({ elements }) => elements) })) : candidates;
        return searches.map(({ host, hits, elements }) => {
            const { place, refusal } = rulesOf(host.args()).locate(
                payload,
                elements.map((element) => areaOf(host, element, hits, point, grip)),
                operation,
            );
            return { host, refusal, place: host === source ? Option.map(place, (hoveredPlace) => startOf(host, hoveredPlace, reach)) : place };
        });
    });
    const reported = locations.filter(({ host, refusal }) => host === source || !Option.exists(refusal, DragPlacement.Refusal.guards.Type));
    return { operation, ...(reported.find(({ place, refusal }) => Option.isSome(place) && Option.isNone(refusal)) ?? reported.find(({ place }) => Option.isSome(place)) ?? { host: source, ...nowhere }) };
};

// --- [POINTER]

const drags = Effect.fnUntraced(function* (host: Host, changes: Stream.Stream<typeof Args.Type>) {
    const { node, args, emit, spaceOf } = host;
    const page = pageOf(node);
    const current = MutableRef.make(Option.none<Drag>());
    const isDeclined = MutableRef.make(false);
    const keys = MutableRef.make<Keys>({ alt: false, ctrl: false, meta: false, shift: false });
    const signal = yield* Effect.abortSignal;
    const images = yield* DragImage.make(node);
    const resting = yield* FiberHandle.makeRuntime<never>();
    const plane = yield* FiberHandle.makeRuntime<never>();
    const bounded = ({ from: list }: Payload, from: Point, to: Point): Point => {
        const { axis } = args().zones?.[list ?? ''] ?? {};
        const area = axis === undefined ? undefined : elementOf(host, zone, list ?? '');
        const map = area && spaceOf(area).fromClient();
        const [start, end] = map === undefined ? [from, to] : [map.transformPoint(from), map.transformPoint(to)];
        return map === undefined ? to : map.inverse().transformPoint(axis === 'inline' ? { x: end.x, y: start.y } : { x: start.x, y: end.y });
    };
    const report = (next: Drag, last?: Drag): void => {
        const [here, there] = [last, next].map((drag) => Option.map(drag?.place ?? Option.none(), containerOf));
        MutableRef.set(current, Option.some(next));
        tell(next.payload, next, last);
        (last?.host === next.host && Equal.equals(here, there) ? [] : [args().rest ?? Duration.millis(500)]).forEach((wait) => {
            resting(
                Effect.sync(() =>
                    current.pipe(
                        MutableRef.get,
                        Option.map((drag) => Option.map(drag.place, (place) => drag.host.emit(Event.Rested({ place })))),
                    ),
                ).pipe(Effect.delay(wait)),
            );
        });
    };
    const aim = (drag: Omit<Drag, keyof Aim>, position: Point): Drag => ({ ...drag, position, ...locate(host, drag, position, operationOf(host, drag.payload, MutableRef.get(keys))) });
    const follow = (point: Point): void => {
        Option.map(MutableRef.get(current), (drag) => {
            const to = bounded(drag.payload, drag.from, point);
            report(aim(drag, to), drag);
            images.follow(to, 'pointer');
        });
    };
    const refresh = (): void => {
        Option.map(MutableRef.get(current), ({ position }) => follow(position));
    };
    const lift = ({ x, y }: Point): void => {
        const hit = rootOf(node).elementFromPoint(x, y);
        const grabbed = Array.findFirst(hit === null ? [] : ancestors(hit), (element) => {
            const owner = element.hasAttribute(item) ? ownerOf(element, item) : undefined;
            return owner === undefined || owner.args().disabled === true ? Option.none() : Option.map(rulesOf(owner.args()).payload(element.getAttribute(item) ?? ''), (payload) => ({ owner, payload }));
        });
        Option.map(
            Option.filter(grabbed, ({ owner }) => owner === host && MutableRef.get(page).holder === undefined),
            ({ payload }) => {
                const rows = [payload.held ?? '', ...payload.ids.filter((id) => id !== payload.held)].flatMap((id) => {
                    const element = elementOf(host, item, id);
                    return element === undefined ? [] : [{ id, element, box: element.getBoundingClientRect() }];
                });
                const visibleRows = rows.filter(({ box }, index) => index === 0 || Boxes.intersects(box, { left: 0, top: 0, right: innerWidth, bottom: innerHeight }));
                visibleRows.slice(0, 1).forEach(({ element, box }) => {
                    const from = { x, y };
                    claim(host);
                    emit(Event.Lifted({ payload, by: 'pointer' }));
                    report(aim({ payload, from, box, size: { width: element.offsetWidth, height: element.offsetHeight }, position: from, imageIds: visibleRows.map(({ id }) => id) }, from));
                    images.lift(
                        visibleRows.map(({ element: row }) => row),
                        from,
                    );
                    plane(
                        spaceOf(node).changes.pipe(
                            Stream.drop(1),
                            Stream.runForEach(() => Effect.sync(refresh)),
                        ),
                    );
                });
            },
        );
        MutableRef.set(isDeclined, Option.isNone(MutableRef.get(current)));
    };
    const land = ({ payload, operation, host: taking, imageIds }: Drag, isDropped: boolean): (() => void) => {
        const rowsIn = () => query(taking, item);
        const before = new Set(rowsIn());
        const isTaken = MutableRef.make(!isDropped);
        const findTargets = () => {
            const added = rowsIn().filter((element) => !before.has(element));
            const copied = (id: string) => (isDropped && (operation === 'copy' || payload.from === null) ? added[payload.ids.indexOf(id)] : undefined);
            const isWaiting = !MutableRef.get(isTaken) || [host, taking].some((owner) => payload.ids.some((id) => HashSet.has(owner.args().pending ?? HashSet.empty(), id)));
            return isWaiting ? Option.none() : Option.some(imageIds.map((id) => added.find((element) => element.getAttribute(item) === id) ?? copied(id) ?? elementOf(taking, item, id) ?? elementOf(host, item, id)));
        };
        images.land(findTargets);
        return () => {
            MutableRef.set(isTaken, true);
            images.land(findTargets);
        };
    };
    const end = (point?: Point): void => {
        MutableRef.set(isDeclined, false);
        Option.map(MutableRef.getAndSet(current, Option.none()), (drag) => {
            const to = point && bounded(drag.payload, drag.from, point);
            const isStill = to !== undefined && to.x === drag.position.x && to.y === drag.position.y && drag.operation === operationOf(host, drag.payload, MutableRef.get(keys));
            const isOffered = Option.exists(drag.place, (place) => Option.isNone(rulesOf(drag.host.args()).refusal(drag.payload, place, drag.operation)));
            const last = to === undefined || (isStill && isOffered) ? drag : aim(drag, to);
            const place = to === undefined || Option.isSome(last.refusal) ? Option.none() : last.place;
            resting(Effect.void);
            plane(Effect.void);
            release(host);
            const landTaken = land(last, Option.isSome(place));
            (last.host === drag.host ? undefined : drag.host)?.emit(Event.Targeted({ payload: drag.payload, ...nowhere, operation: drag.operation }));
            finish(host, last.payload, last, place, landTaken);
        });
    };
    const retain = (now: typeof Args.Type): void => {
        Option.map(MutableRef.get(current), (drag) => Option.match(rulesOf(now).retain(drag.payload), { onNone: () => end(), onSome: (payload) => MutableRef.set(current, Option.some({ ...drag, payload })) }));
    };
    yield* Effect.addFinalizer(() => Effect.sync(end));
    (['keydown', 'keyup'] as const).forEach((type) => {
        (node.ownerDocument.defaultView ?? globalThis.window).addEventListener(
            type,
            (event) => {
                MutableRef.set(keys, keysOf(event));
                refresh();
            },
            { capture: true, signal },
        );
    });
    const options = ({ hold = Duration.millis(250), disabled }: typeof Args.Type) => ({ handle: `[${item}]:not([draggable="true"])`, grip: `[${handle}]`, ignore: controls, hold, disabled });
    const scrollPoint = (move: typeof Move.Event.Type) => {
        const isMoving = (Move.Event.guards.Started(move) || Move.Event.guards.Moved(move)) && !MutableRef.get(isDeclined);
        const hit = isMoving ? rootOf(node).elementFromPoint(move.x, move.y) : null;
        return isMoving ? { x: move.x, y: move.y, over: (hit === null ? undefined : ancestors(hit).find((element) => element.hasAttribute(zone))) ?? hit ?? node } : undefined;
    };
    yield* changes.pipe(
        Stream.runForEach((next) => Effect.sync(() => retain(next))),
        Effect.forkScoped,
    );
    yield* EdgeScroll.stream(node, Move.stream(node, options(args()), Stream.map(changes, options)), scrollPoint, () => args().scroll ?? {}).pipe(
        Stream.runForEach((move) =>
            Effect.sync(() => {
                const { alt, ctrl, meta, shift } = 'alt' in move ? move : MutableRef.get(keys);
                MutableRef.set(keys, { alt, ctrl, meta, shift });
                Move.Event.matchOrElse(move, { Started: (point) => (Option.isSome(MutableRef.get(current)) ? follow(point) : lift(point)), Moved: follow, Ended: end, Cancelled: () => end() }, () => undefined);
            }),
        ),
        Effect.forkScoped({ startImmediately: true }),
    );
});

// --- [KEYS]

const groupsOf = (source: Host, payload: Payload, operation: Operation) =>
    hostsOf(source).flatMap((host) => {
        const rules = rulesOf(host.args());
        const drawnGroups = drawnAreas(host)
            .map(({ place }) => place)
            .filter((place) => Option.isNone(rules.refusal(payload, place, operation)))
            .map((place) => Array.of(place));
        return [...rules.places(payload, operation), ...drawnGroups].map((places) => ({ host, places }));
    });

const includesPlace = ({ host, places }: ReturnType<typeof groupsOf>[number], position: Pick<Aim, 'host'>, place: Place): boolean => host === position.host && places.some((other) => Equal.equals(other, place) || (DragPlacement.Place.guards.At(place) && DragPlacement.Place.guards.At(other) && other.id === place.id));

const cornerIn = (host: Host, id: string): Option.Option<Place> => {
    const card = elementOf(host, item, id);
    const surface = card?.closest<HTMLElement>(`[${zone}]`) ?? undefined;
    const name = surface?.getAttribute(zone) ?? '';
    return Option.map(
        Option.filter(Option.all([Option.fromUndefinedOr(card), Option.fromUndefinedOr(surface)]), () => host.args().zones?.[name]?.surface !== undefined),
        ([row, area]) => {
            const { x, y } = host.spaceOf(area).fromClient().transformPoint(middleOf(row.getBoundingClientRect()));
            return rulesOf(host.args()).snapCorner(name, { x: x - row.offsetWidth / 2 + area.scrollLeft, y: y - row.offsetHeight / 2 + area.scrollTop }, { x: area.scrollWidth, y: area.scrollHeight });
        },
    );
};

const topOf = ({ ids }: Payload, host: Host, area: HTMLElement | undefined, place: Place): number => {
    const rows = area === undefined ? [] : host.rowsOf(area);
    const index = DragPlacement.Place.guards.Between(place) && place.before !== null ? rows.findIndex((row) => row.getAttribute(item) === place.before) : rows.length;
    const firstCarried = Array.takeWhile(rows.slice(0, index).toReversed(), (row) => ids.includes(row.getAttribute(item) ?? '')).at(-1);
    return (firstCarried ?? rows[index])?.getBoundingClientRect().top ?? rows.at(-1)?.getBoundingClientRect().bottom ?? area?.getBoundingClientRect().top ?? 0;
};

const beside = (source: Host, lifted: Lifted, place: Place, axis: 'inline' | 'block', sign: 1 | -1): Option.Option<Pick<Aim, 'host'> & { readonly place: Place }> => {
    const elements = new Map(hostsOf(source).map((host) => [host, elementsIn(host)] as const));
    const boxOf = (element: HTMLElement | undefined) => (element ?? source.node).getBoundingClientRect();
    const toward = <A extends { readonly box: DOMRect }>(origin: DOMRect, candidates: readonly A[]) => Option.flatMap(Boxes.toward(axis, sign)({ boxes: candidates.map(({ box }) => box), origin, view: boxOf(undefined), rtl: false, wrap: false }), (index) => Array.get(candidates, index));
    const [currentGroups, otherGroups] = Array.partition(groupsOf(source, lifted.payload, lifted.operation), (group) => (includesPlace(group, lifted, place) ? Result.succeed(group) : Result.fail(group)));
    const measure = ({ host, places }: (typeof currentGroups)[number]) => places.flatMap((candidate) => Array.fromNullishOr(elements.get(host)?.elementAt(candidate)).map((element) => ({ host, place: candidate, box: boxOf(element) })));
    const areaIn = (host: Host, candidate: Place) => elements.get(host)?.areaOf(containerOf(candidate));
    const areaBox = (host: Host, candidate: Place) => boxOf(areaIn(host, candidate));
    const origin = boxOf(elements.get(lifted.host)?.elementAt(place));
    const inside =
        axis === 'block'
            ? toward(
                  origin,
                  currentGroups.flatMap(measure).filter(({ place: other, box }) => !Equal.equals(other, place) && !Boxes.sameRow(box, origin)),
              )
            : Option.none();
    const inNext = Option.flatMap(
        toward(
            areaBox(lifted.host, place),
            otherGroups.map((group) => ({ group, box: areaBox(group.host, group.places[0]) })),
        ),
        ({ group }) => {
            const places = measure(group);
            const top = topOf(lifted.payload, lifted.host, areaIn(lifted.host, place), place);
            const level = places.find(({ host, place: candidate }) => Math.round(topOf(lifted.payload, host, areaIn(host, candidate), candidate)) >= Math.round(top));
            return Option.fromUndefinedOr((axis === 'inline' ? level : places.at(sign > 0 ? 0 : -1)) ?? places.at(-1));
        },
    );
    return Option.map(
        Option.orElse(inside, () => inNext),
        ({ host, place: next }) => ({ host, place: next }),
    );
};

const arrow = (source: Host, lifted: Lifted, place: Place, { key, shiftKey }: KeyboardEvent): Option.Option<Pick<Aim, 'host'> & { readonly place: Place }> => {
    const { host, payload, operation } = lifted;
    const rules = rulesOf(host.args());
    const { inline, block } = arrows[key] ?? { inline: 0, block: 0 };
    const sign = getComputedStyle(host.node).direction === 'rtl' ? -1 : 1;
    const toStep = (next: Place) => (Equal.equals(next, place) ? Option.none() : Option.some({ host, place: next }));
    const step = (to: Parameters<typeof rules.step>[2]) => toStep(rules.step(payload, place, to, operation));
    const area = elementOf(host, zone, containerOf(place));
    const [first, second] = area === undefined ? [] : host.rowsOf(area);
    const line = area === undefined ? undefined : lineOf(area, first);
    const isRow = first !== undefined && second !== undefined ? Boxes.sameRow(first.getBoundingClientRect(), second.getBoundingClientRect()) : line?.axis === 'inline';
    const direction = (isRow ? inline * sign : block) * (line?.isReversed === true ? -1 : 1);
    const nested = inline === 0 ? Option.none() : step(inline * sign > 0 ? 'indent' : 'outdent');
    const ordered = direction === 0 ? Option.none() : step(direction > 0 ? 'next' : 'previous');
    const pace = shiftKey ? 5 : 1;
    return DragPlacement.Place.guards.At(place) ? toStep(rules.moveBy(place, { x: inline * pace, y: block * pace })) : Option.firstSomeOf([nested, ordered]).pipe(Option.orElse(() => beside(source, lifted, place, inline === 0 ? 'block' : 'inline', inline + block > 0 ? 1 : -1)));
};

const steps = (source: Host, lifted: Lifted, event: KeyboardEvent): Option.Option<Pick<Aim, 'host'> & { readonly place: Place }> => {
    const { host, payload, operation } = lifted;
    const groups = groupsOf(source, payload, operation);
    const current = Option.map(lifted.place, (place) => ({ host, place }));
    const start = Option.orElse(current, () => Option.map(Array.head(groups), (group) => ({ host: group.host, place: group.places[0] })));
    const toEnd = (to: 'first' | 'last') => (from: { readonly host: Host; readonly place: Place }) => ({ host: from.host, place: rulesOf(from.host.args()).step(payload, from.place, to, operation) });
    const toGroup = (by: 1 | -1) => (from: { readonly host: Host; readonly place: Place }) => {
        const next = groups[groups.findIndex((group) => includesPlace(group, from, from.place)) + by];
        return next === undefined ? from : { host: next.host, place: next.places[0] };
    };
    const stepsByKey = { Home: toEnd('first'), End: toEnd('last'), Tab: toGroup(event.shiftKey ? -1 : 1) };
    const keyStep = Option.flatMap(Record.get<string, ReturnType<typeof toEnd>>(stepsByKey, event.key), (to) => Option.map(start, to));
    const arrowStep = event.key in arrows ? Option.flatMap(start, (from) => Option.orElse(arrow(source, { ...lifted, host: from.host }, from.place, event), () => Option.some(from))) : Option.none();
    return Option.orElse(arrowStep, () => keyStep);
};

const presses = (host: Host, changes: Stream.Stream<typeof Args.Type>): Stream.Stream<typeof Event.Type> => {
    const { node } = host;
    const page = pageOf(node);
    const marks = `[${handle}], [${target}]`;
    const readPlace = Schema.decodeOption(PlaceJson);
    const buttonOf = (event: globalThis.Event) => {
        const button =
            event
                .composedPath()
                .find((element) => element instanceof Element)
                ?.closest(marks) ?? undefined;
        const owner = button && ownerOf(button, handle);
        return button === undefined || owner === undefined ? undefined : { button, owner, id: idOf(button) };
    };
    const lifts = (id: string) => {
        const rules = rulesOf(host.args());
        return Option.getOrUndefined(
            Option.map(rules.payload(id), (payload) => {
                const origin = rules.origin(payload, id);
                const place = Option.firstSomeOf([Option.filter(origin, (listed) => Option.isNone(rules.refusal(payload, listed))), drawnOrigin(host, id), origin, cornerIn(host, id)]);
                const aim = { host, place, refusal: Option.none(), operation: rules.operations(payload)[0] ?? 'move' };
                return {
                    state: Turn.Lifted({ payload, ...aim }),
                    consume: true,
                    act: () => {
                        host.emit(Event.Lifted({ payload, by: 'keyboard' }));
                        handleOf(host, id)?.focus();
                        tell(payload, aim);
                    },
                };
            }),
        );
    };
    const drops = (lifted: Lifted, to: Pick<Aim, 'host' | 'place'>, consume = true) => {
        const { payload, operation } = lifted;
        const place = Option.filter(to.place, (candidate) => Option.isNone(rulesOf(to.host.args()).refusal(payload, candidate, operation)));
        const previousHost = lifted.host === to.host ? undefined : lifted.host;
        return {
            state: Option.isSome(place) ? Turn.Placed({ host: to.host, id: payload.held ?? '' }) : Turn.Idle(),
            consume,
            act: () => {
                previousHost?.emit(Event.Targeted({ payload, ...nowhere, operation }));
                finish(host, payload, { ...lifted, host: to.host }, place);
            },
        };
    };
    const cancels = (lifted: Lifted, consume = true) => drops(lifted, { host: lifted.host, place: Option.none() }, consume);
    const press = (turn: Turn, event: MouseEvent) => {
        const { button, owner = host, id } = buttonOf(event) ?? {};
        const buttonPlace = Option.flatMap(Option.fromNullishOr(button?.getAttribute(target)), readPlace);
        const rowPlace = Option.flatMap(Option.fromUndefinedOr(id), (row) =>
            Option.map(
                Array.findFirst(Record.toEntries(owner.args().lists), ([, ids]) => ids.includes(row)),
                ([list]) => DragPlacement.Place.cases.Between.make({ list, before: row }),
            ),
        );
        const isFree = owner === host && id !== undefined && Option.isNone(buttonPlace) && host.args().disabled !== true && MutableRef.get(page).holder === undefined;
        const answered = (lifted: Lifted) => {
            const isItself = owner === host && id !== undefined && lifted.payload.ids.includes(id);
            const to = isItself ? lifted : { host: owner, place: Option.orElse(buttonPlace, () => rowPlace) };
            const inside = event.composedPath().includes(node) ? { state: turn, consume: true } : undefined;
            return button === undefined ? inside : drops(lifted, to);
        };
        const started = isFree && button !== undefined ? lifts(id) : undefined;
        const begun = Turn.$is('Pulled')(turn) && event.detail > 0 ? { state: Turn.Idle(), consume: true } : started;
        return isLifted(turn) ? answered(turn) : begun;
    };
    const steer = (turn: Turn, event: KeyboardEvent) => {
        const isRepeated = event.repeat && event.key === 'Enter' && buttonOf(event)?.owner === host;
        const stepTo = (lifted: Lifted) =>
            Option.map(steps(host, lifted, event), ({ host: next, place }) => {
                const { payload, operation } = lifted;
                const aim = { host: next, place: Option.some(place), refusal: Option.none(), operation };
                return { state: Turn.Lifted({ payload, ...aim }), consume: true, act: () => tell(payload, aim, lifted) };
            });
        const stepped = isRepeated ? { state: turn, consume: true } : Option.getOrUndefined(isLifted(turn) ? stepTo(turn) : Option.none());
        return isLifted(turn) && event.key === 'Escape' ? cancels(turn) : stepped;
    };
    return track<typeof Args.Type, Turn, typeof Event.Type>(
        {
            initial: Turn.Idle(),
            listeners: [
                [
                    node.ownerDocument.defaultView ?? globalThis.window,
                    {
                        click: press,
                        pointerdown: (turn, event) => {
                            const ended = isLifted(turn) ? cancels(turn, false) : { state: Turn.Idle() };
                            return Turn.$is('Idle')(turn) || (isLifted(turn) && buttonOf(event) !== undefined) ? undefined : ended;
                        },
                        pointerup: (turn) => (!isLifted(turn) && MutableRef.get(page).holder === host ? { state: Turn.Pulled() } : undefined),
                        keydown: (turn, event) => (isLifted(turn) || event.composedPath().includes(node) ? steer(turn, event) : undefined),
                    },
                    { capture: true },
                ],
                [node, { focusout: (turn, { relatedTarget }) => (isLifted(turn) && relatedTarget instanceof Node && !hostsOf(host).some((other) => other.node.contains(relatedTarget)) ? cancels(turn, false) : undefined) }],
            ],
            onFlush: (turn, now) => {
                const { activeElement } = rootOf(node);
                const isLost = activeElement === null || activeElement === node.ownerDocument.body;
                const retained = isLifted(turn) && now.disabled !== true ? rulesOf(now).retain(turn.payload) : Option.none();
                const focusTarget = Turn.$match(turn, { Idle: () => undefined, Pulled: () => undefined, Lifted: ({ payload }) => handleOf(host, payload.held ?? ''), Placed: ({ host: owner, id }) => handleOf(owner, id) });
                (isLost ? focusTarget : undefined)?.focus();
                return isLifted(turn) ? Option.match(retained, { onNone: () => cancels(turn, false), onSome: (payload) => (payload === turn.payload ? undefined : { state: Turn.Lifted({ ...turn, payload }) }) }) : undefined;
            },
            draw: (turn, last) => {
                const isMoved = isLifted(turn) && isLifted(last) && !Equal.equals(turn.place, last.place);
                (isLifted(turn) === isLifted(last) ? [] : [isLifted(turn) ? claim : release]).forEach((change) => change(host));
                (isMoved ? Option.toArray(turn.place).map((place) => elementsIn(turn.host).elementAt(place)) : []).forEach((element) => element?.scrollIntoView({ block: 'nearest', inline: 'nearest' }));
            },
        },
        host.args(),
        changes,
    );
};

// --- [OUTSIDE]

const receives = (host: Host, changes: Stream.Stream<typeof Args.Type>): Stream.Stream<typeof Event.Type> => {
    const { node } = host;
    const page = pageOf(node);
    const setNative = (native?: Page['native']): void => {
        MutableRef.update(page, (state) => ({ ...state, native }));
    };
    const outside = (types: readonly string[]) => DragPlacement.Payload.make({ ids: [], held: null, types, from: null });
    const find = (event: DragEvent, transfer: DataTransfer, now: typeof Args.Type) => {
        const { native } = MutableRef.get(page);
        const from = { x: event.clientX, y: event.clientY };
        const tokens = Array.dedupe(Record.values(now.zones ?? {}).flatMap(({ accept = [] }) => accept));
        const payload = native?.payload ?? outside(tokens.filter((token) => Option.isSome(ExternalDrop.offers(transfer, { accept: [token] }))));
        const operation = operationOf(native?.host ?? host, payload, keysOf(event));
        const grip = { payload, from, box: { left: from.x, top: from.y, right: from.x, bottom: from.y }, size: { width: 0, height: 0 } };
        const hits = hitsIn(host, native?.host ?? host, payload, from);
        const areas = hits.filter((element) => element instanceof HTMLElement).filter((element) => element.hasAttribute(zone) && ownerOf(element, zone) === host);
        const location =
            payload.types.length === 0
                ? nowhere
                : rulesOf(now).locate(
                      payload,
                      areas.map((area) => areaOf(host, area, hits, from, grip)),
                      operation,
                  );
        return { payload, operation, ...location };
    };
    const outer = ExternalDrop.follow<typeof Args.Type, typeof Event.cases.Targeted.Type, Effect.Effect<typeof Event.Type>>(
        node,
        {
            over: (event, transfer, now) => {
                const { payload, place, refusal, operation } = find(event, transfer, now);
                const isOffered = now.disabled !== true && Option.isSome(place) && Option.isNone(refusal);
                return payload.types.length > 0 || transfer.types.includes('Files') ? { over: isOffered ? Option.some(Event.Targeted({ payload, place, refusal, operation })) : Option.none(), operation } : undefined;
            },
            drop: (event, transfer, now) => {
                const { place, refusal, payload, operation } = find(event, transfer, now);
                return Option.map(now.disabled === true || Option.isSome(refusal) ? Option.none() : place, (destination) => {
                    const { native } = MutableRef.get(page);
                    const { accept = [] } = now.zones?.[containerOf(destination)] ?? {};
                    setNative();
                    (native === undefined || native.host === host ? undefined : native.host)?.emit(Event.Exited({ payload, operation }));
                    return native === undefined ? Effect.map(ExternalDrop.take(transfer, { accept, ...Struct.pick(now, ['directories', 'multiple']) }), (received) => Event.Received({ place: destination, operation, ...received })) : Effect.succeed(Event.Dropped({ payload, place: destination, operation }));
                });
            },
        },
        host.args(),
        changes,
    ).pipe(
        Stream.mapEffect((report) => {
            const exited = Event.Targeted({ payload: MutableRef.get(page).native?.payload ?? outside([]), ...nowhere, operation: 'copy' });
            const over = report._tag === 'Over' ? report.over : exited;
            return report._tag === 'Dropped' ? report.dropped : Effect.succeed(over);
        }),
    );
    const draggableItems = track<typeof Args.Type, null, typeof Event.Type>(
        {
            initial: null,
            listeners: [
                [
                    node,
                    {
                        dragstart: (state, event, now) => {
                            const row = event.target instanceof Element && event.target.hasAttribute(item) && ownerOf(event.target, item) === host ? event.target : undefined;
                            const payload = row === undefined || now.disabled === true ? Option.none<Payload>() : rulesOf(now).payload(row.getAttribute(item) ?? '');
                            return Option.getOrUndefined(Option.map(payload, (carried) => ({ state, emit: [Event.Lifted({ payload: carried, by: 'pointer' })], act: () => setNative({ host, payload: carried }) })));
                        },
                    },
                ],
                [
                    node.ownerDocument,
                    {
                        dragend: (state, event) => {
                            const { native } = MutableRef.get(page);
                            const effect = Array.findFirst(DragPlacement.Operation.literals, (operation) => operation === event.dataTransfer?.dropEffect);
                            const emit = Option.match(effect, { onNone: () => Event.Cancelled(), onSome: (operation) => Event.Exited({ payload: native?.payload ?? outside([]), operation }) });
                            return native?.host === host ? { state, emit: [emit], act: () => setNative() } : undefined;
                        },
                    },
                    { capture: true },
                ],
            ],
        },
        host.args(),
        changes,
    );
    return Stream.merge(draggableItems, outer);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const stream = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type> = Stream.succeed(args)): Stream.Stream<typeof Event.Type> =>
    Stream.callback<() => typeof Event.Type>(
        Effect.fnUntraced(function* (events) {
            const latest = MutableRef.make(args);
            const page = pageOf(node);
            const spaces = new WeakMap<HTMLElement, CoordinateSpace>();
            const rows = new Map<HTMLElement, readonly HTMLElement[]>();
            const host: Host = {
                node,
                args: () => MutableRef.get(latest),
                emit: (event, onTaken) => {
                    Queue.offerUnsafe(events, () => {
                        onTaken?.();
                        return event;
                    });
                },
                spaceOf: (element) => spaces.getOrInsertComputed(element, () => new CoordinateSpace(element)),
                rowsOf: (area) => rows.getOrInsertComputed(area, () => query(host, item, area).filter((element) => element.parentElement?.closest(`[${zone}]`) === area)),
            };
            yield* Effect.acquireRelease(
                Effect.sync(() => MutableRef.update(page, (state) => ({ ...state, hosts: [...state.hosts, host] }))),
                () => Effect.sync(() => MutableRef.update(page, (state) => ({ ...state, hosts: state.hosts.filter((other) => other !== host) }))),
            );
            yield* Renderer.onFlush({ after: () => rows.clear() });
            yield* changes.pipe(
                Stream.runForEach((next) => Effect.sync(() => MutableRef.set(latest, next))),
                Effect.forkScoped({ startImmediately: true }),
            );
            yield* drags(host, changes);
            yield* Stream.merge(presses(host, changes), receives(host, changes)).pipe(
                Stream.runForEach((event) => Effect.sync(() => host.emit(event))),
                Effect.forkScoped({ startImmediately: true }),
            );
        }),
    ).pipe(Stream.map((take) => take()));

const DragDrop = Object.assign(Mount.makeStream('DragDrop', { args: Args }, stream), { Args, Event, stream, item, handle, zone, ...Struct.pick(DragImage, ['image', 'preview']), place: (place: Place) => ({ [target]: Schema.encodeSync(PlaceJson)(place) }) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { DragDrop };
