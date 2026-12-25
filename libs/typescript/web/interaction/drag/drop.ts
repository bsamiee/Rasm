import { detectPlatform } from '@tanstack/hotkeys';
import { Array, Data, Duration, Effect, Equal, FiberHandle, Function, HashSet, MutableRef, Number, Option, Order, Queue, Record, Schema, Stream, Struct } from 'effect';
import { Mount, Renderer, UiSchema } from 'effect/ui';
import { ancestors } from '#/ancestors';
import { Boxes } from '#/boxes';
import { CoordinateSpace } from '#/coordinate-space';
import { ExternalDrop } from '#/drag/external';
import { DragImage } from '#/drag/image';
import { DragPlacement } from '#/drag/placement';
import { readFinalLayout } from '#/final-layout';
import { Move } from '#/pointer/move';
import { scrollContainers } from '#/scroll/containers';
import { EdgeScroll } from '#/scroll/edge';
import { track } from '#/track';

// --- [VALUES] --------------------------------------------------------------------------

const item = 'data-drag-drop-item';

const handle = 'data-drag-drop-handle';

const zone = 'data-drag-drop-zone';

const placeAttribute = 'data-drag-drop-place';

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

interface Modifiers {
    readonly alt: boolean;
    readonly ctrl: boolean;
    readonly meta: boolean;
    readonly shift: boolean;
}

interface Host {
    readonly node: HTMLElement;
    readonly args: () => typeof Args.Type;
    readonly emit: (event: typeof Event.Type, onDelivered?: () => void) => void;
    readonly spaceOf: (element: HTMLElement) => CoordinateSpace;
    readonly rowsOf: (area: HTMLElement) => readonly HTMLElement[];
    readonly zones: () => readonly HTMLElement[];
}

interface Position {
    readonly host: Host;
    readonly place: Place;
}

interface Target {
    readonly host: Host;
    readonly rules: ReturnType<typeof DragPlacement.of>;
    readonly place: Option.Option<Place>;
    readonly refusal: Option.Option<typeof DragPlacement.Refusal.Type>;
    readonly operation: Operation;
}

interface RunningDrag {
    readonly source: Host;
    readonly payload: Payload;
    readonly isNative: boolean;
    readonly target?: Target;
}

interface Page {
    readonly hosts: Map<Element, Host>;
    readonly drag: MutableRef.MutableRef<RunningDrag | undefined>;
}

interface PointerDrag {
    readonly payload: Payload;
    readonly start: Point;
    readonly box: { readonly left: number; readonly top: number; readonly right: number; readonly bottom: number };
    readonly size: { readonly width: number; readonly height: number };
    readonly position: Point;
    readonly target: Target;
    readonly imageIds: readonly string[];
}

type KeyboardDrag = Data.TaggedEnum<{ readonly Idle: Record<never, never>; readonly Lifted: { readonly payload: Payload; readonly target: Target }; readonly Placed: { readonly host: Host; readonly id: string } }>;

type Lifted = Extract<KeyboardDrag, { readonly _tag: 'Lifted' }>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const KeyboardDrag = Data.taggedEnum<KeyboardDrag>();

const isLifted = KeyboardDrag.$is('Lifted');

const idle = KeyboardDrag.Idle();

const nowhere = { place: Option.none(), refusal: Option.none() };

const getRules = Function.memoize(DragPlacement.of);

const getCarriedIds = Function.memoize(({ ids }: Payload): ReadonlySet<string> => new Set(ids));

const readModifiers = ({ altKey, ctrlKey, metaKey, shiftKey }: { readonly altKey: boolean; readonly ctrlKey: boolean; readonly metaKey: boolean; readonly shiftKey: boolean }): Modifiers => ({ alt: altKey, ctrl: ctrlKey, meta: metaKey, shift: shiftKey });

const chooseOperation = (source: Host, payload: Payload, { alt, ctrl, meta, shift }: Modifiers): Operation => {
    const offered = getRules(source.args()).operations(payload);
    const [copies, moves, links] = detectPlatform() === 'mac' ? [alt, meta, ctrl] : [ctrl, shift, alt];
    const [requested] = [...(copies ? ['copy'] : []), ...(links ? ['link'] : []), ...(moves ? ['move'] : [])];
    return offered.find((operation) => operation === requested) ?? offered[0] ?? 'move';
};

const createTarget = (host: Host, operation: Operation, place: Option.Option<Place> = Option.none(), refusal: Target['refusal'] = Option.none()): Target => ({ host, rules: getRules(host.args()), place, refusal, operation });

const getContainer = DragPlacement.Place.match({ Between: ({ list }) => list, On: ({ id }) => id, At: ({ id }) => id });

const getMiddle = ({ left, top, right, bottom }: PointerDrag['box']): Point => ({ x: (left + right) / 2, y: (top + bottom) / 2 });

const getDistance = ({ x, y }: Point, { left, top, right, bottom }: PointerDrag['box']): number => Math.hypot(Math.max(left - x, 0, x - right), Math.max(top - y, 0, y - bottom));

const clampInside = (value: number, start: number, end: number): number => Number.clamp(value, { minimum: start + 1, maximum: Number.max(start + 1, end - 1) });

// --- [PAGE]

const openPage = Function.memoize((_document: Document): Page => ({ hosts: new Map(), drag: MutableRef.make<RunningDrag | undefined>(undefined) }));

const getPage = ({ ownerDocument }: Element): Page => openPage(ownerDocument);

const listHosts = (source: Host): readonly Host[] => [...getPage(source.node).hosts.values()].filter((host) => host === source || host.args().disabled !== true).toSorted((one, other) => ((one.node.compareDocumentPosition(other.node) & Node.DOCUMENT_POSITION_PRECEDING) === 0 ? -1 : 1));

const findOwner = (element: Element, attribute: string): Host | undefined => {
    const { hosts } = getPage(element);
    return Option.getOrUndefined(Array.findFirst(ancestors(element).slice(attribute === zone ? 0 : 1), (ancestor) => Option.fromUndefinedOr(hosts.get(ancestor))));
};

const query = ({ node }: Host, attribute: string, { root = node, id }: { readonly root?: Element; readonly id?: string } = {}): readonly HTMLElement[] => {
    const { hosts } = getPage(node);
    const hasInner = hosts.keys().some((other) => other !== node && node.contains(other));
    const isOwn = (element: Element | null): boolean => element === node || (element !== null && !hosts.has(element) && isOwn(element.parentElement));
    const isMounted = attribute === zone && root === node && (id === undefined ? node.hasAttribute(zone) : node.getAttribute(zone) === id);
    const inside = Array.fromIterable(root.querySelectorAll<HTMLElement>(id === undefined ? `[${attribute}]` : `[${attribute}="${CSS.escape(id)}"]`));
    return [...(isMounted ? [node] : []), ...(hasInner ? inside.filter((element) => isOwn(attribute === zone ? element : element.parentElement)) : inside)];
};

const startDrag = (drag: RunningDrag): void => {
    MutableRef.set(getPage(drag.source.node).drag, drag);
};

const endDrag = (source: Host): void => {
    const { drag } = getPage(source.node);
    const running = MutableRef.get(drag);
    const { host, operation } = running?.source === source && running.target !== undefined ? running.target : { host: source, operation: 'move' as const };
    MutableRef.set(drag, running?.source === source ? undefined : running);
    (host === source || running === undefined ? undefined : host)?.emit(Event.Targeted({ payload: running?.payload ?? DragPlacement.Payload.make({ ids: [], activeId: null, types: [], from: null }), ...nowhere, operation }));
};

const setTarget = (source: Host, payload: Payload, target: Target): void => {
    const { drag } = getPage(source.node);
    const previous = MutableRef.get(drag)?.target;
    const isSame = previous?.host === target.host && Equal.equals(Struct.pick(previous, ['place', 'refusal', 'operation']), Struct.pick(target, ['place', 'refusal', 'operation']));
    MutableRef.update(drag, (running) => running && { ...running, payload, target });
    (previous?.host === target.host ? undefined : previous?.host)?.emit(Event.Targeted({ payload, ...nowhere, operation: target.operation }));
    (isSame ? undefined : target.host)?.emit(Event.Targeted({ payload, ...Struct.pick(target, ['place', 'refusal', 'operation']) }));
};

const finish = (source: Host, payload: Payload, { host, operation }: Target, place: Option.Option<Place>, onDelivered?: () => void): void => {
    Option.map(place, (destination) => host.emit(Event.Dropped({ payload, place: destination, operation }), onDelivered));
    (host === source && Option.isSome(place) ? undefined : source)?.emit(Option.match(place, { onNone: () => Event.Cancelled(), onSome: () => Event.Exited({ payload, operation }) }));
};

// --- [ELEMENTS]

const findRoot = (node: Element): Document | ShadowRoot => {
    const root = node.getRootNode();
    return root instanceof ShadowRoot ? root : node.ownerDocument;
};

const findScrolled = (hit: Element): Element => ancestors(hit).find((element) => element.hasAttribute(zone)) ?? hit;

const readItemId = (element: Element | null | undefined) => element?.closest(`[${item}]`)?.getAttribute(item) ?? undefined;

const findElement = (host: Host, attribute: string, id: string): HTMLElement | undefined => query(host, attribute, { id })[0];

const findArea = (host: Host, id: string): HTMLElement | undefined => findElement(host, zone, id) ?? findElement(host, item, id);

const findHandle = (host: Host, id: string): HTMLElement | undefined => {
    const row = findElement(host, item, id);
    return row === undefined ? undefined : [row, ...query(host, handle, { root: row })].find((element) => element.hasAttribute(handle) && readItemId(element) === id);
};

const findPlaceElement = (host: Host, place: Place): HTMLElement | undefined => {
    const area = findArea(host, getContainer(place));
    const before = DragPlacement.Place.guards.Between(place) ? Option.fromNullishOr(place.before) : Option.none();
    const last = DragPlacement.Place.guards.Between(place) && area !== undefined ? host.rowsOf(area).at(-1) : undefined;
    return Option.match(before, { onNone: () => last, onSome: (id) => findElement(host, item, id) }) ?? area;
};

const isCarried = ({ node }: Host, payload: Payload, element: Element): boolean => ancestors(element).some((ancestor) => getCarriedIds(payload).has(ancestor.getAttribute(item) ?? '') && node.contains(ancestor));

const isAvailable = (source: Host, payload: Payload, { host, place, operation }: Pick<Target, 'host' | 'place' | 'operation'>): boolean =>
    getPage(source.node).hosts.get(host.node) === host && (host === source || host.args().disabled !== true) && Option.exists(place, (candidate) => getRules(host.args()).accepts(payload, candidate, operation) && findArea(host, getContainer(candidate)) !== undefined);

// --- [LOCATING]

const readLine = (area: Element, row?: Element) => {
    const { display, flexDirection, gridAutoFlow, gridTemplateColumns } = getComputedStyle(row?.parentElement ?? area);
    const isFlex = display.endsWith('flex');
    const isGrid = display.endsWith('grid') && (gridAutoFlow.startsWith('column') || gridTemplateColumns.split(' ').length > 1);
    const isBeside = row !== undefined && getComputedStyle(row).display.startsWith('inline');
    return { axis: isGrid || isBeside || (isFlex && flexDirection.startsWith('row')) ? 'inline' : 'block', isReversed: isFlex && flexDirection.endsWith('reverse') } as const;
};

const measureArea = (source: Host, { host, area, path }: { readonly host: Host; readonly area: HTMLElement; readonly path: readonly Element[] }, point: Point, { payload, start, box, size }: Pick<PointerDrag, 'payload' | 'start' | 'box' | 'size'>) => {
    const map = host.spaceOf(area).fromClient();
    const localPoint = map.transformPoint(point);
    const middle = getMiddle(box);
    const measureBox = (center: Point, { width, height }: PointerDrag['size']) => {
        const { x, y } = map.transformPoint(center);
        return { left: x - width / 2, top: y - height / 2, right: x + width / 2, bottom: y + height / 2 };
    };
    const measureElement = (element: HTMLElement) => measureBox(getMiddle(element.getBoundingClientRect()), { width: element.offsetWidth, height: element.offsetHeight });
    const rtl = getComputedStyle(area).direction === 'rtl';
    const rows = host.rowsOf(area);
    const rowElements = new Set<Element>(rows);
    return {
        host,
        rules: getRules(host.args()),
        isForeign: host !== source,
        zone: area.getAttribute(zone) ?? '',
        rows: rows.map((row) => ({
            id: row.getAttribute(item) ?? '',
            rect: () => {
                const rect = measureElement(row);
                const top = Number.ReducerMin.combineAll([zone, item].flatMap((attribute) => query(host, attribute, { root: row }).slice(0, 1)).map((element) => measureElement(element).top));
                return top > rect.top && top < rect.bottom ? { ...rect, bottom: top } : rect;
            },
        })),
        hoveredId: Option.fromNullishOr(path.find((element) => rowElements.has(element))?.getAttribute(item)),
        box: { left: 0, top: 0, right: area.clientWidth, bottom: area.clientHeight },
        rtl,
        line: readLine(area, rows[0]),
        point: localPoint,
        isUnderPointer: path.includes(area),
        dragged: { id: payload.activeId ?? '', rect: measureBox({ x: middle.x + point.x - start.x, y: middle.y + point.y - start.y }, size) },
        travel: (localPoint.x - map.transformPoint(start).x) * (rtl ? -1 : 1),
        scroll: { x: area.scrollLeft, y: area.scrollTop },
        extent: { x: area.scrollWidth, y: area.scrollHeight },
    };
};

const findPath = (source: Host, payload: Payload, { x, y }: Point): readonly Element[] => {
    const findTop = (root: Document | ShadowRoot): Element | undefined => {
        const top = root.elementsFromPoint(x, y).find((element) => !isCarried(source, payload, element));
        const inner = [top?.shadowRoot, ...getPage(source.node).hosts.keys().map(findRoot)].find((other) => other instanceof ShadowRoot && other !== root && other.host === top);
        return inner instanceof ShadowRoot ? (findTop(inner) ?? top) : top;
    };
    const top = findTop(source.node.ownerDocument);
    return top === undefined ? [] : ancestors(top);
};

const listHoveredZones = (source: Host, path: readonly Element[]) =>
    path.flatMap((area) => {
        const host = area instanceof HTMLElement && area.hasAttribute(zone) ? findOwner(area, zone) : undefined;
        return host === undefined || !(area instanceof HTMLElement) || (host !== source && host.args().disabled === true) ? [] : [{ host, area, path }];
    });

const findNearbyZone = (source: Host, payload: Payload, point: Point, reach: PointerDrag['box'], hovered: ReturnType<typeof listHoveredZones>) => {
    const inner = hovered[0]?.area;
    const isInReach = (area: HTMLElement) => Boxes.intersects(area.getBoundingClientRect(), reach) && (inner === undefined || inner.contains(area)) && !hovered.some((other) => other.area === area) && !isCarried(source, payload, area);
    const candidates = listHosts(source)
        .flatMap((host) => host.zones().map((area) => ({ host, area })))
        .filter(({ area }) => isInReach(area))
        .map(({ host, area }) => {
            const visible = Boxes.meet([area.getBoundingClientRect(), ...scrollContainers(area).map((container) => container.visible())]);
            const nearest = { x: clampInside(point.x, visible.left, visible.right), y: clampInside(point.y, visible.top, visible.bottom) };
            return { host, area, nearest, isVisible: Boxes.intersects(visible, reach), distance: getDistance(point, visible) };
        })
        .filter(({ isVisible }) => isVisible)
        .toSorted(Order.mapInput(Number.Order, ({ distance }) => distance));
    return Array.findFirst(candidates, ({ host, area, nearest }) => (findPath(source, payload, nearest).includes(area) ? Option.some({ host, area, path: [] }) : Option.none()));
};

const listUndeclaredZones = (host: Host) => {
    const { lists, zones = {} } = host.args();
    return host
        .zones()
        .map((area) => ({ area, place: DragPlacement.Place.cases.On.make({ id: area.getAttribute(zone) ?? '', side: 'center' }) }))
        .filter(({ place: { id } }) => !Record.has(lists, id) && !Record.has(zones, id));
};

const alignToStart = (host: Host, hovered: Place, reach: PointerDrag['box']): Place => {
    const undeclaredZones = listUndeclaredZones(host).map(({ area, place }) => ({ area, place, box: area.getBoundingClientRect() }));
    return Option.match(
        Array.findFirst(undeclaredZones, ({ place }) => Equal.equals(place, hovered)),
        {
            onNone: () => hovered,
            onSome: (current) => {
                const { width, height } = current.box;
                const inset = Math.min(reach.right - reach.left, width) / 2;
                const start = { x: getComputedStyle(current.area).direction === 'rtl' ? reach.right - inset : reach.left + inset, y: reach.top + Math.min(reach.bottom - reach.top, height) / 2 };
                const isSameSize = ({ box }: typeof current) => Math.abs(box.width - width) < 1 && Math.abs(box.height - height) < 1;
                return Array.min(
                    [current, ...undeclaredZones.filter(isSameSize)],
                    Order.mapInput(Number.Order, ({ box }: typeof current) => getDistance(start, box)),
                ).place;
            },
        },
    );
};

const locate = (source: Host, drag: Pick<PointerDrag, 'payload' | 'start' | 'box' | 'size'>, point: Point, operation: Operation): Target =>
    readFinalLayout(source.node.ownerDocument.documentElement, () => {
        const { start, box } = drag;
        const reach = { left: box.left + point.x - start.x, top: box.top + point.y - start.y, right: box.right + point.x - start.x, bottom: box.bottom + point.y - start.y };
        const hovered = listHoveredZones(source, findPath(source, drag.payload, point));
        const areas = [...hovered, ...Option.toArray(findNearbyZone(source, drag.payload, point, reach, hovered))].map((area) => measureArea(source, area, point, drag));
        return Option.match(DragPlacement.locate(drag.payload, areas, operation), { onNone: () => createTarget(source, operation), onSome: ({ area: { host }, place, refusal }) => createTarget(host, operation, Option.some(host === source ? alignToStart(host, place, reach) : place), refusal) });
    });

// --- [POINTER]

const trackPointer = Effect.fnUntraced(function* (host: Host, changes: Stream.Stream<typeof Args.Type>) {
    const { node, args, emit, spaceOf } = host;
    const page = getPage(node);
    const press = MutableRef.make<Option.Option<PointerDrag> | undefined>(undefined);
    const modifiers = MutableRef.make<Modifiers>({ alt: false, ctrl: false, meta: false, shift: false });
    const getDrag = () => MutableRef.get(press) ?? Option.none();
    const signal = yield* Effect.abortSignal;
    const images = yield* DragImage.make(node);
    const forkRest = yield* FiberHandle.makeRuntime<never>();
    const forkChanges = yield* FiberHandle.makeRuntime<never>();
    const forkFlush = yield* FiberHandle.makeRuntime<never>();
    const constrain = ({ from }: Payload, start: Point, to: Point): Point => {
        const { axis } = args().zones?.[from ?? ''] ?? {};
        const area = axis === undefined ? undefined : findElement(host, zone, from ?? '');
        const map = area && spaceOf(area).fromClient();
        const [localStart, localEnd] = map === undefined ? [start, to] : [map.transformPoint(start), map.transformPoint(to)];
        return map === undefined ? to : map.inverse().transformPoint(axis === 'inline' ? { x: localEnd.x, y: localStart.y } : { x: localStart.x, y: localEnd.y });
    };
    const findTarget = (drag: Pick<PointerDrag, 'payload' | 'start' | 'box' | 'size'>, point: Point) => locate(host, drag, point, chooseOperation(host, drag.payload, MutableRef.get(modifiers)));
    const report = (drag: PointerDrag, previous?: Target): void => {
        const { payload, target } = drag;
        const [last, next] = [previous?.place ?? Option.none(), target.place].map(Option.map(getContainer));
        MutableRef.set(press, Option.some(drag));
        setTarget(host, payload, target);
        const rest = Effect.sync(() => Option.map(getDrag(), ({ target: { host: owner, place } }) => Option.map(place, (current) => owner.emit(Event.Rested({ place: current })))));
        (previous?.host === target.host && Equal.equals(last, next) ? [] : [args().rest ?? Duration.millis(500)]).forEach((wait) => {
            forkRest(Effect.delay(rest, wait));
        });
    };
    const follow = (point: Point): void => {
        Option.map(getDrag(), (drag) => {
            const position = constrain(drag.payload, drag.start, point);
            report({ ...drag, position, target: findTarget(drag, position) }, drag.target);
            images.follow(position, 'pointer');
        });
    };
    const refresh = (): void => {
        Option.map(getDrag(), ({ position }) => follow(position));
    };
    const lift = ({ x, y }: Point): Option.Option<PointerDrag> => {
        const hit = findRoot(node).elementFromPoint(x, y);
        const grabbed = Array.findFirst(hit === null ? [] : ancestors(hit), (element) => {
            const owner = element.hasAttribute(item) ? findOwner(element, item) : undefined;
            return owner === undefined || owner.args().disabled === true ? Option.none() : Option.map(getRules(owner.args()).payload(element.getAttribute(item) ?? ''), (payload) => ({ owner, payload }));
        });
        return Option.flatMap(
            Option.filter(grabbed, ({ owner }) => owner === host && MutableRef.get(page.drag) === undefined),
            ({ payload }) => {
                const rows = new Map(query(host, item).map((element) => [element.getAttribute(item) ?? '', element] as const));
                const view = { left: 0, top: 0, right: innerWidth, bottom: innerHeight };
                const visibleRows = [payload.activeId ?? '', ...payload.ids.filter((id) => id !== payload.activeId)].flatMap((id) => Array.fromNullishOr(rows.get(id)).map((element) => ({ id, element, box: element.getBoundingClientRect() }))).filter(({ box }, index) => index === 0 || Boxes.intersects(box, view));
                return Option.map(Array.head(visibleRows), ({ element: { offsetWidth, offsetHeight }, box }) => {
                    const size = { width: offsetWidth, height: offsetHeight };
                    const start = { x, y };
                    startDrag({ source: host, payload, isNative: false });
                    emit(Event.Lifted({ payload, by: 'pointer' }));
                    const target = findTarget({ payload, start, box, size }, start);
                    images.lift(
                        visibleRows.map(({ element }) => element),
                        start,
                    );
                    forkChanges(
                        spaceOf(node).changes.pipe(
                            Stream.drop(1),
                            Stream.runForEach(() => Effect.sync(refresh)),
                        ),
                    );
                    return { payload, start, box, size, position: start, target, imageIds: visibleRows.map(({ id }) => id) };
                });
            },
        );
    };
    const start = (point: Point): void => {
        const isPressed = MutableRef.get(press) !== undefined;
        const lifted = isPressed ? Option.none() : lift(point);
        MutableRef.update(press, (current) => current ?? lifted);
        Option.match(lifted, { onNone: refresh, onSome: (drag) => report(drag) });
    };
    const land = ({ payload, target: { operation, host: destination }, imageIds }: PointerDrag, isDropped: boolean): (() => void) => {
        const listRows = () => query(destination, item);
        const rowsBefore = new Set(listRows());
        const isDelivered = MutableRef.make(!isDropped);
        const findTargets = () => {
            const addedRows = listRows().filter((element) => !rowsBefore.has(element));
            const findCopy = (id: string) => (isDropped && (operation === 'copy' || payload.from === null) ? addedRows[payload.ids.indexOf(id)] : undefined);
            const isWaiting = !MutableRef.get(isDelivered) || [host, destination].some((owner) => payload.ids.some((id) => HashSet.has(owner.args().pending ?? HashSet.empty(), id)));
            return isWaiting ? Option.none() : Option.some(imageIds.map((id) => addedRows.find((element) => element.getAttribute(item) === id) ?? findCopy(id) ?? findElement(destination, item, id) ?? findElement(host, item, id)));
        };
        images.land(findTargets);
        return () => {
            MutableRef.set(isDelivered, true);
            images.land(findTargets);
        };
    };
    const end = (point?: Point): void => {
        const ended = getDrag();
        MutableRef.update(press, (current) => current && Option.none());
        Option.map(ended, (drag) => {
            const { payload, position, target } = drag;
            const to = point && constrain(payload, drag.start, point);
            const isStill = to !== undefined && to.x === position.x && to.y === position.y && target.operation === chooseOperation(host, payload, MutableRef.get(modifiers));
            const last = to === undefined || (isStill && isAvailable(host, payload, target)) ? target : findTarget(drag, to);
            const place = to === undefined || Option.isSome(last.refusal) ? Option.none() : last.place;
            forkRest(Effect.void);
            forkChanges(Effect.void);
            endDrag(host);
            finish(host, payload, last, place, land({ ...drag, target: last }, Option.isSome(place)));
        });
    };
    const release = (point?: Point): void => {
        end(point);
        MutableRef.set(press, undefined);
    };
    const reconcile = (): void => {
        Option.map(getDrag(), (drag) =>
            Option.match(getRules(args()).retain(drag.payload), {
                onNone: () => end(),
                onSome: (payload) => {
                    MutableRef.set(press, Option.some({ ...drag, payload }));
                    (Option.isNone(drag.target.place) || Option.isSome(drag.target.refusal) || isAvailable(host, payload, drag.target) ? [] : [refresh]).forEach((run) => run());
                },
            }),
        );
    };
    yield* Effect.addFinalizer(() => Effect.sync(end));
    yield* Renderer.onFlush({
        after: () => {
            Option.map(getDrag(), () => forkFlush(Effect.map(Effect.yieldNow, reconcile)));
        },
    });
    (['keydown', 'keyup'] as const).forEach((type) => {
        (node.ownerDocument.defaultView ?? globalThis.window).addEventListener(
            type,
            (event) => {
                MutableRef.set(modifiers, readModifiers(event));
                refresh();
            },
            { capture: true, signal },
        );
    });
    const getMoveOptions = ({ hold = Duration.millis(250), disabled }: typeof Args.Type) => ({ handle: `[${item}]:not([draggable="true"])`, grip: `[${handle}]`, ignore: controls, hold, disabled });
    const getScrollPoint = (move: typeof Move.Event.Type) => (Move.Event.guards.Started(move) || Move.Event.guards.Moved(move) ? { x: move.x, y: move.y, over: findScrolled(findRoot(node).elementFromPoint(move.x, move.y) ?? node) } : undefined);
    yield* EdgeScroll.stream(node, Move.stream(node, getMoveOptions(args()), Stream.map(changes, getMoveOptions)), getScrollPoint, () => (Option.isSome(getDrag()) ? (args().scroll ?? {}) : { edge: 0 })).pipe(
        Stream.runForEach((move) =>
            Effect.sync(() => {
                MutableRef.set(modifiers, 'alt' in move ? Struct.pick(move, ['alt', 'ctrl', 'meta', 'shift']) : MutableRef.get(modifiers));
                Move.Event.matchOrElse(move, { Started: start, Moved: follow, Ended: release, Cancelled: () => release() }, () => undefined);
            }),
        ),
        Effect.forkScoped({ startImmediately: true }),
    );
});

// --- [KEYS]

const listGroups = (source: Host, payload: Payload, operation: Operation) =>
    listHosts(source).flatMap((host) => {
        const rules = getRules(host.args());
        const undeclaredGroups = listUndeclaredZones(host)
            .map(({ place }) => place)
            .filter((place) => rules.accepts(payload, place, operation))
            .map((place) => Array.of(place));
        return [...rules.places(payload, operation), ...undeclaredGroups].map((places) => ({ host, places }));
    });

const findUndeclaredOrigin = (host: Host, id: string): Option.Option<Place> =>
    Option.flatMap(Option.fromUndefinedOr(findElement(host, item, id)), (row) => {
        const { left, top, right } = row.getBoundingClientRect();
        const x = getComputedStyle(row).direction === 'rtl' ? right - 1 : left + 1;
        const corner = { left: x, top: top + 1, right: x, bottom: top + 1 };
        return Option.map(
            Array.findFirst(listUndeclaredZones(host), ({ area }) => Boxes.intersects(corner, area.getBoundingClientRect())),
            ({ place }) => place,
        );
    });

const includesPosition = ({ host, places }: ReturnType<typeof listGroups>[number], position: Position): boolean => host === position.host && places.some((place) => DragPlacement.isSame(place, position.place));

const findCorner = (host: Host, id: string): Option.Option<Place> => {
    const row = findElement(host, item, id);
    const area = row?.closest<HTMLElement>(`[${zone}]`) ?? undefined;
    const name = area?.getAttribute(zone) ?? '';
    return Option.map(host.args().zones?.[name]?.surface === undefined ? Option.none() : Option.all([Option.fromUndefinedOr(row), Option.fromUndefinedOr(area)]), ([{ offsetWidth, offsetHeight }, surface]) => {
        const { x, y } = host
            .spaceOf(surface)
            .fromClient()
            .transformPoint(getMiddle((row ?? surface).getBoundingClientRect()));
        return getRules(host.args()).snapCorner(name, { x: x - offsetWidth / 2 + surface.scrollLeft, y: y - offsetHeight / 2 + surface.scrollTop }, { x: surface.scrollWidth, y: surface.scrollHeight });
    });
};

const findOrigin = (host: Host, payload: Payload, id: string): Option.Option<Place> => {
    const rules = getRules(host.args());
    const origin = rules.origin(payload, id);
    return Option.firstSomeOf([Option.filter(origin, (place) => rules.accepts(payload, place)), findUndeclaredOrigin(host, id), origin, findCorner(host, id)]);
};

const createCellFinder = (source: Host, host: Host, payload: Payload, place: Place) => {
    const area = findArea(host, getContainer(place));
    const element = area?.closest<HTMLElement>(`[${zone}]`) ?? undefined;
    const rows = element === undefined ? [] : host.rowsOf(element);
    const remainingRows = rows.filter((row) => host !== source || !getCarriedIds(payload).has(row.getAttribute(item) ?? ''));
    const indices = new Map(remainingRows.map((row, index) => [row.getAttribute(item) ?? '', index] as const));
    const findCell = DragPlacement.Place.match({ Between: ({ before }) => (before === null && area !== element ? area : (rows[before === null ? remainingRows.length : (indices.get(before) ?? rows.length)] ?? rows.at(-1) ?? element)), On: ({ id }) => findArea(host, id), At: ({ id }) => findArea(host, id) });
    return { element, rows, findCell };
};

const findPositionBeside = (source: Host, payload: Payload, operation: Operation, from: Position, axis: 'inline' | 'block', sign: 1 | -1): Option.Option<Position> => {
    const measure = (element: Element | undefined) => (element ?? source.node).getBoundingClientRect();
    const { element, findCell } = createCellFinder(source, from.host, payload, from.place);
    const cell = measure(findCell(from.place));
    const groups = listGroups(source, payload, operation);
    const current = groups.findIndex((group) => includesPosition(group, from));
    const findToward = <A extends { readonly box: DOMRect }>(origin: DOMRect, candidates: readonly A[]) => Option.flatMap(Boxes.toward(axis, sign)({ boxes: candidates.map(({ box }) => box), origin, view: origin, rtl: false, wrap: false }), (index) => Array.get(candidates, index));
    const inLines =
        axis === 'block'
            ? findToward(
                  cell,
                  (groups[current]?.places ?? []).map((place) => ({ host: from.host, place, box: measure(findCell(place)) })).filter(({ box }) => !Boxes.sameRow(box, cell)),
              )
            : Option.none();
    const enter = ({ host, places }: (typeof groups)[number]): Position => {
        const finder = createCellFinder(source, host, payload, places[0]);
        const measurePlace = (place: Place) => measure(finder.findCell(place));
        const ordered = sign > 0 ? places : places.toReversed();
        const nearest =
            axis === 'block'
                ? findToward(
                      cell,
                      ordered.map((place) => ({ place, box: measurePlace(place) })),
                  )
                : Array.findFirst(
                      places.map((place) => ({ place })),
                      ({ place }) => Math.round(measurePlace(place).top) >= Math.round(cell.top),
                  );
        return { host, place: Option.match(nearest, { onNone: () => places.at(-1) ?? places[0], onSome: ({ place }) => place }) };
    };
    const inNextZone = findToward(
        measure(element),
        groups.filter((_, index) => index !== current).map((group) => ({ group, box: measure(findArea(group.host, getContainer(group.places[0]))) })),
    );
    return Option.orElse(
        Option.map(inLines, ({ host, place }) => ({ host, place })),
        () => Option.map(inNextZone, ({ group }) => enter(group)),
    );
};

const findArrowPosition = (source: Host, payload: Payload, operation: Operation, from: Position, { key, shiftKey }: KeyboardEvent): Option.Option<Position> => {
    const { host, place } = from;
    const rules = getRules(host.args());
    const { inline, block } = arrows[key] ?? { inline: 0, block: 0 };
    const { element, rows, findCell } = createCellFinder(source, host, payload, place);
    const sign = getComputedStyle(element ?? host.node).direction === 'rtl' ? -1 : 1;
    const line = element === undefined ? undefined : readLine(element, rows[0]);
    const cell = findCell(place);
    const index = cell === undefined ? -1 : rows.indexOf(cell);
    const isBeside = [rows[index - 1], rows[index + 1]].some((row) => row !== undefined && cell !== undefined && Boxes.sameRow(row.getBoundingClientRect(), cell.getBoundingClientRect()));
    const direction = (isBeside || line?.axis === 'inline' ? inline * sign : block) * (line?.isReversed === true ? -1 : 1);
    const toPosition = (next: Place): Option.Option<Position> => (Equal.equals(next, place) ? Option.none() : Option.some({ host, place: next }));
    const step = (to: Parameters<typeof rules.step>[2]) => toPosition(rules.step(payload, place, to, operation));
    const nested = inline === 0 ? Option.none() : step(inline * sign > 0 ? 'indent' : 'outdent');
    const ordered = direction === 0 ? Option.none() : step(direction > 0 ? 'next' : 'previous');
    const count = shiftKey ? 5 : 1;
    return DragPlacement.Place.guards.At(place) ? toPosition(rules.moveBy(place, { x: inline * count, y: block * count })) : Option.firstSomeOf([nested, ordered]).pipe(Option.orElse(() => findPositionBeside(source, payload, operation, from, inline === 0 ? 'block' : 'inline', inline + block > 0 ? 1 : -1)));
};

const findKeyPosition = (source: Host, { payload, target }: Lifted, event: KeyboardEvent): Option.Option<Position> => {
    const { host, operation } = target;
    const groups = listGroups(source, payload, operation);
    const start = Option.orElse(
        Option.map(target.place, (place): Position => ({ host, place })),
        () => Option.map(Array.head(groups), (group): Position => ({ host: group.host, place: group.places[0] })),
    );
    const moveToEnd = (to: 'first' | 'last') => (from: Position) => ({ host: from.host, place: getRules(from.host.args()).step(payload, from.place, to, operation) });
    const moveByZone = (offset: 1 | -1) => (from: Position) => {
        const next = groups[groups.findIndex((group) => includesPosition(group, from)) + offset];
        return next === undefined ? from : { host: next.host, place: next.places[0] };
    };
    const moveByArrow = (from: Position) => Option.getOrElse(findArrowPosition(source, payload, operation, from, event), () => from);
    const moves: Record.ReadonlyRecord<string, (from: Position) => Position> = { ...Record.map(arrows, () => moveByArrow), Home: moveToEnd('first'), End: moveToEnd('last'), Tab: moveByZone(event.shiftKey ? -1 : 1) };
    return Option.flatMap(Record.get(moves, event.key), (move) => Option.map(start, move));
};

const trackKeyboard = (host: Host, changes: Stream.Stream<typeof Args.Type>): Stream.Stream<typeof Event.Type> => {
    const { node } = host;
    const page = getPage(node);
    const readPlace = Schema.decodeOption(PlaceJson);
    const findButton = (event: globalThis.Event) => {
        const pressed = event.composedPath().find((element) => element instanceof Element);
        const button = pressed?.closest(`[${handle}], [${placeAttribute}]`) ?? undefined;
        const owner = button && findOwner(button, handle);
        return button === undefined || owner === undefined ? undefined : { button, owner, id: readItemId(button) };
    };
    const lift = (id: string) => {
        const rules = getRules(host.args());
        return Option.getOrUndefined(
            Option.map(rules.payload(id), (payload) => {
                const target = createTarget(host, rules.operations(payload)[0] ?? 'move', findOrigin(host, payload, id));
                return {
                    state: KeyboardDrag.Lifted({ payload, target }),
                    consume: true,
                    act: () => {
                        host.emit(Event.Lifted({ payload, by: 'keyboard' }));
                        findHandle(host, id)?.focus();
                        setTarget(host, payload, target);
                    },
                };
            }),
        );
    };
    const move = (payload: Payload, target: Target) => ({ state: KeyboardDrag.Lifted({ payload, target }), consume: true, act: () => setTarget(host, payload, target) });
    const drop = ({ payload, target: { operation } }: Lifted, destination: Pick<Target, 'host' | 'place'>, consume = true) => {
        const place = isAvailable(host, payload, { ...destination, operation }) ? destination.place : Option.none();
        return { state: Option.isSome(place) ? KeyboardDrag.Placed({ host: destination.host, id: payload.activeId ?? '' }) : idle, consume, act: () => finish(host, payload, createTarget(destination.host, operation), place) };
    };
    const cancel = (lifted: Lifted, consume = true) => drop(lifted, { host, place: Option.none() }, consume);
    const answer = (lifted: Lifted, event: MouseEvent) => {
        const { button, owner = host, id } = findButton(event) ?? {};
        const buttonPlace = Option.flatMap(Option.fromNullishOr(button?.getAttribute(placeAttribute)), readPlace);
        const rowPlace = Option.map(
            Array.findFirst(Record.toEntries(owner.args().lists), ([, ids]) => id !== undefined && ids.includes(id)),
            ([list]) => DragPlacement.Place.cases.Between.make({ list, before: id ?? null }),
        );
        const isItself = owner === host && id !== undefined && getCarriedIds(lifted.payload).has(id);
        const isInside = event.composedPath().includes(node);
        const destination = isItself ? lifted.target : { host: owner, place: Option.orElse(buttonPlace, () => rowPlace) };
        const ignoredClick = isInside ? { state: lifted, consume: true } : undefined;
        return button === undefined ? ignoredClick : drop(lifted, destination);
    };
    const press = (event: MouseEvent) => {
        const { button, owner, id } = findButton(event) ?? {};
        const isFree = owner === host && button?.hasAttribute(placeAttribute) === false && host.args().disabled !== true && MutableRef.get(page.drag) === undefined;
        return isFree && id !== undefined ? lift(id) : undefined;
    };
    const handleKey = (state: KeyboardDrag, event: KeyboardEvent) => {
        const isRepeated = event.repeat && event.key === 'Enter' && findButton(event)?.owner === host;
        const moved = isLifted(state) ? Option.map(findKeyPosition(host, state, event), ({ host: next, place }) => move(state.payload, createTarget(next, state.target.operation, Option.some(place)))) : Option.none();
        const next = isRepeated ? { state, consume: true } : Option.getOrUndefined(moved);
        return isLifted(state) && event.key === 'Escape' ? cancel(state) : next;
    };
    const reconcile = (lifted: Lifted, now: typeof Args.Type) =>
        Option.match(now.disabled === true ? Option.none() : getRules(now).retain(lifted.payload), {
            onNone: () => cancel(lifted, false),
            onSome: (payload) => {
                const { host: destination, rules, operation, place } = lifted.target;
                const { isListed } = getRules(destination.args());
                const candidates = [
                    createTarget(
                        destination,
                        operation,
                        Option.map(place, (missing) => rules.replaceMissing(missing, isListed)),
                    ),
                    createTarget(host, operation, findOrigin(host, payload, payload.activeId ?? '')),
                ];
                const hasTarget = Option.isNone(place) || isAvailable(host, payload, lifted.target);
                const replaceTarget = () =>
                    Option.match(
                        Array.findFirst(candidates, (target) => isAvailable(host, payload, target)),
                        { onNone: () => cancel(lifted, false), onSome: (target) => move(payload, target) },
                    );
                const payloadUpdate = payload === lifted.payload ? undefined : { state: KeyboardDrag.Lifted({ ...lifted, payload }) };
                return hasTarget ? payloadUpdate : replaceTarget();
            },
        });
    return track<typeof Args.Type, KeyboardDrag, typeof Event.Type>(
        {
            initial: idle,
            listeners: [
                [node.ownerDocument, { click: (state, event) => (isLifted(state) ? answer(state, event) : press(event)) }, { capture: true }],
                [
                    node.ownerDocument.defaultView ?? globalThis.window,
                    {
                        pointerdown: (state, event) => {
                            const ended = isLifted(state) ? cancel(state, false) : { state: idle };
                            return state === idle || (isLifted(state) && findButton(event) !== undefined) ? undefined : ended;
                        },
                        keydown: (state, event) => (isLifted(state) || event.composedPath().includes(node) ? handleKey(state, event) : undefined),
                    },
                    { capture: true },
                ],
                [
                    node,
                    {
                        focusout: (state, { relatedTarget }) => {
                            const isInside = relatedTarget instanceof Node && listHosts(host).some((other) => other.node.contains(relatedTarget));
                            const ended = isLifted(state) && relatedTarget instanceof Node && !isInside ? cancel(state, false) : undefined;
                            return KeyboardDrag.$is('Placed')(state) && relatedTarget instanceof Node ? { state: idle } : ended;
                        },
                    },
                ],
            ],
            onFlush: (state, now) => {
                const { activeElement } = findRoot(node);
                const isFocusLost = activeElement === null || activeElement === node.ownerDocument.body;
                const element = isFocusLost ? KeyboardDrag.$match(state, { Idle: () => undefined, Lifted: ({ payload }) => findHandle(host, payload.activeId ?? ''), Placed: ({ host: owner, id }) => findHandle(owner, id) }) : undefined;
                element?.focus();
                const settled = KeyboardDrag.$is('Placed')(state) && element !== undefined ? { state: idle } : undefined;
                return isLifted(state) ? reconcile(state, now) : settled;
            },
            draw: (state, previous) => {
                (isLifted(state) && !isLifted(previous) ? [state] : []).forEach(({ payload, target }) => startDrag({ source: host, payload, isNative: false, target: { ...target, ...nowhere } }));
                (isLifted(previous) && !isLifted(state) ? [host] : []).forEach(endDrag);
                const place = isLifted(state) && isLifted(previous) && !Equal.equals(state.target.place, previous.target.place) ? state.target.place : Option.none();
                Option.map(place, (current) => isLifted(state) && findPlaceElement(state.target.host, current)?.scrollIntoView({ block: 'nearest', inline: 'nearest' }));
            },
        },
        host.args(),
        changes,
    );
};

// --- [NATIVE]

const getNativeDrag = (node: Element): RunningDrag | undefined => {
    const running = MutableRef.get(getPage(node).drag);
    return running?.isNative === true ? running : undefined;
};

const createExternalPayload = (types: readonly string[] = []) => DragPlacement.Payload.make({ ids: [], activeId: null, types, from: null });

const readNativeDrag = (host: Host, transfer: DataTransfer): Pick<RunningDrag, 'source' | 'payload'> =>
    getNativeDrag(host.node) ?? { source: host, payload: createExternalPayload(Array.dedupe(Record.values(host.args().zones ?? {}).flatMap(({ accept = [] }) => accept)).filter((token) => Option.isSome(ExternalDrop.offers(transfer, { accept: [token] })))) };

const scrollNativeDrag = (host: Host): Stream.Stream<unknown> => {
    const { node } = host;
    const { hosts } = getPage(node);
    const takes = (transfer: DataTransfer) => (element: Element) => {
        const other = hosts.get(element);
        return other !== undefined && other.args().disabled !== true && readNativeDrag(other, transfer).payload.types.length > 0;
    };
    const getScrollPoint = (event: DragEvent) => {
        const { clientX, clientY, dataTransfer } = event;
        const hit = event.composedPath().find((target) => target instanceof Element);
        return hit !== undefined && dataTransfer !== null && ancestors(hit).find(takes(dataTransfer)) === node ? { x: clientX, y: clientY, over: findScrolled(hit) } : undefined;
    };
    const stop = () => ({ state: [], emit: [undefined] });
    const points = track<null, readonly EventTarget[], ReturnType<typeof getScrollPoint>>(
        {
            initial: [],
            listeners: [
                [
                    node.ownerDocument,
                    {
                        dragenter: (entered, event) => ({ state: ExternalDrop.enterTarget(entered, event), emit: [getScrollPoint(event)] }),
                        dragover: (state, event) => ({ state, emit: [getScrollPoint(event)] }),
                        dragleave: (entered, event) => {
                            const state = ExternalDrop.leaveTarget(entered, event);
                            return { state, emit: state.length > 0 ? [] : [undefined] };
                        },
                        drop: stop,
                        dragend: stop,
                    },
                    { capture: true },
                ],
            ],
        },
        null,
    );
    return EdgeScroll.stream(node, points, Function.identity, () => (getNativeDrag(node)?.source ?? host).args().scroll ?? {});
};

const trackNativeDrag = (host: Host, changes: Stream.Stream<typeof Args.Type>): Stream.Stream<typeof Event.Type> => {
    const { node } = host;
    const getNative = () => getNativeDrag(node);
    const find = (event: DragEvent, transfer: DataTransfer, now: typeof Args.Type) => {
        const { source, payload } = readNativeDrag(host, transfer);
        const point = { x: event.clientX, y: event.clientY };
        const operation = chooseOperation(source, payload, readModifiers(event));
        const start = { payload, start: point, box: { left: point.x, top: point.y, right: point.x, bottom: point.y }, size: { width: 0, height: 0 } };
        const areas = now.disabled === true || payload.types.length === 0 ? [] : listHoveredZones(source, findPath(source, payload, point)).filter((area) => area.host === host);
        const location = DragPlacement.locate(
            payload,
            areas.map((area) => measureArea(source, area, point, start)),
            operation,
        );
        return { payload, operation, place: Option.flatMap(location, ({ place, refusal }) => (Option.isNone(refusal) ? Option.some(place) : Option.none())) };
    };
    const external = ExternalDrop.follow<typeof Args.Type, typeof Event.cases.Targeted.Type, Effect.Effect<typeof Event.Type>>(
        node,
        {
            over: (event, transfer, now) => {
                const { payload, place, operation } = find(event, transfer, now);
                return Option.map(place, () => ({ over: Event.Targeted({ payload, place, refusal: Option.none(), operation }), operation }));
            },
            drop: (event, transfer, now) => {
                const { payload, place, operation } = find(event, transfer, now);
                return Option.map(place, (destination) => {
                    const native = getNative();
                    const { accept = [] } = now.zones?.[getContainer(destination)] ?? {};
                    (native === undefined ? [] : [native.source]).forEach(endDrag);
                    (native === undefined || native.source === host ? undefined : native.source)?.emit(Event.Exited({ payload, operation }));
                    return native === undefined ? Effect.map(ExternalDrop.take(transfer, { accept, ...Struct.pick(now, ['directories', 'multiple']) }), (received) => Event.Received({ place: destination, operation, ...received })) : Effect.succeed(Event.Dropped({ payload, place: destination, operation }));
                });
            },
        },
        host.args(),
        changes,
    ).pipe(
        Stream.mapEffect((report) => {
            const exited = Event.Targeted({ payload: getNative()?.payload ?? createExternalPayload(), ...nowhere, operation: 'copy' });
            return report._tag === 'Dropped' ? report.dropped : Effect.succeed(report._tag === 'Over' ? report.over : exited);
        }),
    );
    const end = (state: null, dropEffect?: DataTransfer['dropEffect']) => {
        const native = getNative();
        const effect = Array.findFirst(DragPlacement.Operation.literals, (operation) => operation === dropEffect);
        return native?.source === host ? { state, emit: [Option.match(effect, { onNone: () => Event.Cancelled(), onSome: (operation) => Event.Exited({ payload: native.payload, operation }) })], act: () => endDrag(host) } : undefined;
    };
    const items = track<typeof Args.Type, null, typeof Event.Type>(
        {
            initial: null,
            listeners: [
                [
                    node,
                    {
                        dragstart: (state, { target }, now) => {
                            const row = target instanceof Element && target.hasAttribute(item) && findOwner(target, item) === host ? target : undefined;
                            const payload = row === undefined || now.disabled === true ? Option.none<Payload>() : getRules(now).payload(row.getAttribute(item) ?? '');
                            return Option.getOrUndefined(Option.map(payload, (carried) => ({ state, emit: [Event.Lifted({ payload: carried, by: 'pointer' })], act: () => startDrag({ source: host, payload: carried, isNative: true }) })));
                        },
                    },
                ],
                [node.ownerDocument, { dragend: (state, event) => end(state, event.dataTransfer?.dropEffect), pointermove: (state, { buttons }) => (buttons === 0 ? end(state) : undefined) }, { capture: true }],
            ],
        },
        host.args(),
        changes,
    );
    return Stream.merge(items, external);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const stream = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type> = Stream.succeed(args)): Stream.Stream<typeof Event.Type> =>
    Stream.callback<() => typeof Event.Type>(
        Effect.fnUntraced(function* (events) {
            const latest = MutableRef.make(args);
            const { hosts } = getPage(node);
            const host: Host = {
                node,
                args: () => MutableRef.get(latest),
                emit: (event, onDelivered) => {
                    Queue.offerUnsafe(events, () => {
                        onDelivered?.();
                        return event;
                    });
                },
                spaceOf: Function.memoize((element: HTMLElement) => new CoordinateSpace(element)),
                rowsOf: (area) => MutableRef.get(rowsByArea)(area),
                zones: () => MutableRef.get(zones) ?? MutableRef.setAndGet(zones, query(host, zone)) ?? [],
            };
            const zones = MutableRef.make<readonly HTMLElement[] | undefined>(undefined);
            const memoizeRows = () => Function.memoize((area: HTMLElement) => query(host, item).filter((element) => element.parentElement?.closest(`[${zone}]`)?.getAttribute(zone) === area.getAttribute(zone)));
            const rowsByArea = MutableRef.make(memoizeRows());
            yield* Effect.acquireRelease(
                Effect.sync(() => hosts.set(node, host)),
                () =>
                    Effect.sync(() => {
                        endDrag(host);
                        (hosts.get(node) === host ? [node] : []).forEach((mounted) => {
                            hosts.delete(mounted);
                        });
                    }),
            );
            yield* Renderer.onFlush({
                after: () => {
                    MutableRef.set(rowsByArea, memoizeRows());
                    MutableRef.set(zones, undefined);
                },
            });
            yield* changes.pipe(
                Stream.runForEach((next) => Effect.sync(() => MutableRef.set(latest, next))),
                Effect.forkScoped({ startImmediately: true }),
            );
            yield* trackPointer(host, changes);
            yield* scrollNativeDrag(host).pipe(Stream.runDrain, Effect.forkScoped({ startImmediately: true }));
            yield* Stream.merge(trackKeyboard(host, changes), trackNativeDrag(host, changes)).pipe(
                Stream.runForEach((event) => Effect.sync(() => host.emit(event))),
                Effect.forkScoped({ startImmediately: true }),
            );
        }),
    ).pipe(Stream.map((take) => take()));

const DragDrop = Object.assign(Mount.makeStream('DragDrop', { args: Args }, stream), { Args, Event, stream, item, handle, zone, ...Struct.pick(DragImage, ['image', 'preview']), place: (place: Place) => ({ [placeAttribute]: Schema.encodeSync(PlaceJson)(place) }) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { DragDrop };
