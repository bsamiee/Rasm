import { Array, Equal, Function, HashMap, HashSet, MutableHashMap, Number, Option, Order, Record, Result, Schema, Struct } from 'effect';
import { Boxes } from '#/boxes';

// --- [VALUES] --------------------------------------------------------------------------

const lines = { block: { start: 'top', end: 'bottom', sign: 1 }, raised: { start: 'bottom', end: 'top', sign: -1 }, inline: { start: 'left', end: 'right', sign: 1 }, mirrored: { start: 'right', end: 'left', sign: -1 } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Side = Schema.Literals(['center', 'top', 'bottom', 'inline-start', 'inline-end']);

const Operation = Schema.Literals(['move', 'copy', 'link']);

const Place = Schema.TaggedUnion({ Between: { list: Schema.String, before: Schema.NullOr(Schema.String) }, On: { id: Schema.String, side: Side }, At: { id: Schema.String, x: Schema.Finite, y: Schema.Finite } });

const Payload = Schema.Struct({ ids: Schema.Array(Schema.String), activeId: Schema.NullOr(Schema.String), types: Schema.Array(Schema.String), from: Schema.NullOr(Schema.String) });

const Refusal = Schema.TaggedUnion({ Type: {}, Full: { capacity: Schema.Natural }, Inside: {}, Pinned: {}, Refused: { reason: Schema.String } });

const Length = Schema.Finite.check(Schema.isGreaterThan(0));

const Zone = Schema.Struct({
    accept: Schema.optional(Schema.Array(Schema.String)),
    capacity: Schema.optional(Schema.Natural),
    operations: Schema.optional(Schema.Array(Operation)),
    axis: Schema.optional(Schema.Literals(['inline', 'block'])),
    indent: Schema.optional(Length),
    onto: Schema.optional(Schema.Array(Schema.String)),
    sides: Schema.optional(Schema.Array(Side)),
    edge: Schema.optional(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 0.5 }))),
    surface: Schema.optional(Schema.Struct({ ...Struct.Record(['grid', 'parts'], Schema.optionalKey(Schema.Struct({ x: Length, y: Length }))), bounds: Schema.optionalKey(Schema.Struct(Struct.Record(['left', 'top', 'right', 'bottom'], Schema.Finite))) })),
});

const Board = Schema.Struct({
    lists: Schema.Record(Schema.String, Schema.Array(Schema.String)),
    types: Schema.optional(Schema.Record(Schema.String, Schema.String)),
    zones: Schema.optional(Schema.Record(Schema.String, Zone)),
    ...Struct.Record(['selected', 'still', 'pinned', 'closed'], Schema.optional(Schema.HashSet(Schema.String))),
    refused: Schema.optional(Schema.Array(Schema.Struct({ place: Place, refusal: Refusal }))),
});

interface Point {
    readonly x: number;
    readonly y: number;
}

interface Rect {
    readonly left: number;
    readonly top: number;
    readonly right: number;
    readonly bottom: number;
}

interface Area {
    readonly zone: string;
    readonly rows: readonly { readonly id: string; readonly rect: () => Rect }[];
    readonly hoveredId: Option.Option<string>;
    readonly box: Rect;
    readonly rtl: boolean;
    readonly line: { readonly axis: 'inline' | 'block'; readonly isReversed: boolean };
    readonly point: Point;
    readonly isUnderPointer: boolean;
    readonly dragged: { readonly id: string; readonly rect: Rect };
    readonly travel: number;
    readonly scroll: Point;
    readonly extent: Point;
}

type Surface = NonNullable<(typeof Zone.Type)['surface']>;

interface Drop {
    readonly payload: typeof Payload.Type;
    readonly place: typeof Place.Type;
    readonly operation: typeof Operation.Type;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const between = (list: string, before?: string) => Place.cases.Between.make({ list, before: before ?? null });

const withoutPosition = (place: typeof Place.Type): typeof Place.Type => (Place.guards.At(place) ? Place.cases.At.make({ id: place.id, x: 0, y: 0 }) : place);

const isSame = (one: typeof Place.Type, other: typeof Place.Type): boolean => (Place.guards.Between(one) && Place.guards.Between(other) ? one.list === other.list && one.before === other.before : Equal.equals(withoutPosition(one), withoutPosition(other)));

const getContainer = Place.match({ Between: ({ list }) => list, On: ({ id }) => id, At: ({ id }) => id });

const memoizeByOperation = <A extends object>(create: (payload: typeof Payload.Type, operation: typeof Operation.Type) => A) => {
    const byOperation = Record.map({ move: 'move', copy: 'copy', link: 'link' } as const, (operation) => Function.memoize((payload: typeof Payload.Type) => create(payload, operation)));
    return (payload: typeof Payload.Type, operation: typeof Operation.Type = 'move'): A => byOperation[operation](payload);
};

// --- [GEOMETRY]

const fractionOf = (value: number, start: number, end: number) => (end > start ? (value - start) / (end - start) : 0);

const findInsertion = (rows: Area['rows'], isPassed: (rect: Rect, index: number) => boolean): number => {
    const search = (low: number, high: number): number => {
        const middle = Math.floor((low + high) / 2);
        const rect = low < high ? rows[middle]?.rect() : undefined;
        const [from, to] = rect !== undefined && isPassed(rect, middle) ? [middle + 1, high] : [low, middle];
        return rect === undefined ? low : search(from, to);
    };
    return search(0, rows.length);
};

const readFlow = ({ rows, line }: Area, index: number): 'block' | 'inline' | 'wrapped' => {
    const rectAt = (position: number) => rows[position]?.rect();
    const isBeside = (one: Rect | undefined, other: Rect | undefined) => one !== undefined && other !== undefined && Boxes.sameRow(one, other);
    const isInline = rows.length === 1 ? line.axis === 'inline' : [0, index - 1, index].some((first) => isBeside(rectAt(first), rectAt(first + 1)));
    const flow = rows.length < 2 || isBeside(rectAt(0), rectAt(rows.length - 1)) ? 'inline' : 'wrapped';
    return isInline ? flow : 'block';
};

const findLineInsertion = (area: Area, flow: 'block' | 'inline', source: number): number => {
    const { rows, dragged, rtl, line } = area;
    const { start, end, sign } = lines[({ inline: rtl === line.isReversed ? 'inline' : 'mirrored', block: line.isReversed ? 'raised' : 'block' } as const)[flow]];
    const sourceRect = rows[source]?.rect();
    const gap = sourceRect === undefined ? 0 : ((rows[source + 1]?.rect()[start] ?? sourceRect[end]) - sourceRect[start]) * sign;
    return findInsertion(rows, (rect, index) => dragged.rect[start] * sign + (source >= 0 && index > source ? gap : 0) >= ((rect[start] + rect[end]) / 2) * sign);
};

const findWrappedInsertion = ({ rows, point, rtl, hoveredId, line: { isReversed } }: Area, source: number): number => {
    const line = findInsertion(rows, ({ bottom }) => bottom <= point.y);
    const first = rows[line]?.rect();
    const cells = first === undefined ? [] : Array.takeWhile(rows.slice(line), (row) => Boxes.sameRow(row.rect(), first));
    const nearest = Array.match(cells, {
        onEmpty: () => -1,
        onNonEmpty: (row) =>
            rows.indexOf(
                Array.min(
                    row,
                    Order.combine(
                        Order.mapInput(Number.Order, (cell: (typeof cells)[number]) => Math.abs(Number.clamp(point.x, { minimum: cell.rect().left, maximum: cell.rect().right }) - point.x)),
                        Order.mapInput(Order.Boolean, (cell: (typeof cells)[number]) => cell.rect().right <= point.x),
                    ),
                ),
            ),
    });
    const hovered = Option.match(hoveredId, { onNone: () => nearest, onSome: (id) => rows.findIndex((row) => row.id === id) });
    const rect = rows[hovered]?.rect();
    const isPast = source >= 0 ? hovered >= source : rect !== undefined && point.x > (rect.left + rect.right) / 2 === (rtl === isReversed);
    return hovered < 0 ? rows.length : hovered + (isPast ? 1 : 0);
};

const findNearestSide = (sides: readonly (typeof Side.Type)[], edge: number, { point, box, rtl }: Area): Option.Option<typeof Side.Type> => {
    const x = fractionOf(point.x, box.left, box.right);
    const y = fractionOf(point.y, box.top, box.bottom);
    const distances = { 'inline-start': rtl ? 1 - x : x, 'inline-end': rtl ? x : 1 - x, top: y, bottom: 1 - y, center: edge };
    return Array.match(sides, {
        onEmpty: Option.none,
        onNonEmpty: (offeredSides) =>
            Option.some(
                Array.min(
                    offeredSides,
                    Order.mapInput(Number.Order, (side: typeof Side.Type) => distances[side]),
                ),
            ),
    });
};

const getStep = ({ grid, parts }: Surface): Point => (parts === undefined ? (grid ?? { x: 0, y: 0 }) : { x: 1, y: 1 });

const snapToSurface = (surface: Surface, { x, y }: Point): Point => {
    const { parts = { x: Infinity, y: Infinity }, bounds = { left: parts.x < Infinity ? 0 : -Infinity, top: parts.y < Infinity ? 0 : -Infinity, right: parts.x - 1, bottom: parts.y - 1 } } = surface;
    const step = getStep(surface);
    const snap = (value: number, size: number, minimum: number, maximum: number) => Number.clamp(size > 0 ? Math.round(value / size) * size : value, { minimum, maximum });
    return { x: snap(x, step.x, bounds.left, bounds.right), y: snap(y, step.y, bounds.top, bounds.bottom) };
};

const toSurfaceUnits = ({ parts }: Surface, { x, y }: Point, extent: Point): Point => (parts === undefined ? { x, y } : { x: (x / extent.x) * parts.x, y: (y / extent.y) * parts.y });

// --- [BOARD]

const createRules = ({ lists, types = {}, zones = {}, selected = HashSet.empty(), still = HashSet.empty(), pinned = HashSet.empty(), closed = HashSet.empty(), refused = [] }: typeof Board.Type) => {
    const reasons = HashMap.fromIterable(refused.map(({ place, refusal: reason }) => [withoutPosition(place), reason] as const));
    const positions = new Map(Record.toEntries(lists).flatMap(([list, ids]) => ids.map((id, index) => [id, { list, index }] as const)));
    const listAncestors = (start: string): readonly string[] =>
        Array.unfold({ id: Option.some(start), visited: HashSet.empty<string>() }, ({ id, visited }) =>
            Option.map(
                Option.filter(id, (current) => !HashSet.has(visited, current)),
                (current) => [current, { id: Option.fromUndefinedOr(positions.get(current)?.list), visited: HashSet.add(visited, current) }] as const,
            ),
        );
    const getListZone = (id: string): typeof Zone.Type =>
        Option.getOrElse(
            Array.findFirst(listAncestors(id), (ancestor, index) => Option.filter(Option.fromUndefinedOr(zones[ancestor]), ({ indent }) => index === 0 || indent !== undefined)),
            () => ({}),
        );
    const isTree = (list: string) => getListZone(list).indent !== undefined;
    const isList = (id: string) => Record.has(lists, id);
    const isLocal = ({ from }: typeof Payload.Type) => from === null || isList(from);
    const getCarried = Function.memoize((payload: typeof Payload.Type) => {
        const carriedIds = new Set(isLocal(payload) ? payload.ids : []);
        return (id: string): boolean => carriedIds.has(id) || (carriedIds.size > 0 && (isList(id) || isTree(positions.get(id)?.list ?? '')) && listAncestors(id).some((ancestor) => carriedIds.has(ancestor)));
    });
    const findNext = (id: string, isRemoved: (id: string) => boolean): string | undefined => {
        const position = positions.get(id);
        return position && lists[position.list]?.find((other, index) => index > position.index && !isRemoved(other));
    };
    const listDescendants = (list: string): readonly string[] => (lists[list] ?? []).flatMap((id) => [id, ...(isList(id) && positions.get(id)?.list === list ? listDescendants(id) : [])]);

    // --- [REFUSAL]

    const getZone = (place: typeof Place.Type): typeof Zone.Type => {
        const id = getContainer(place);
        const findSurface = () => Record.values(zones).find(({ onto = [] }) => onto.includes(types[id] ?? ''));
        return zones[id] ?? (Place.guards.Between(place) || positions.has(id) ? getListZone(id) : findSurface()) ?? {};
    };

    const pins = Record.map(lists, (ids) => {
        const isPinned = (id: string) => HashSet.has(pinned, id);
        const trailing = Array.takeWhile(ids.toReversed(), isPinned).length;
        return HashSet.isEmpty(pinned) ? [] : ids.flatMap((id, index) => (isPinned(id) ? [{ index, isLast: trailing < ids.length && index >= ids.length - trailing }] : []));
    });

    const getRefuse = memoizeByOperation((payload, operation) => {
        const { ids, types: carriedTypes } = payload;
        const carriedIds = new Set(isLocal(payload) ? ids : []);
        const indicesByList = Array.groupBy(
            [...carriedIds].flatMap((id) => Array.fromNullishOr(positions.get(id))),
            ({ list }) => list,
        );
        const refuseContainer = (place: typeof Place.Type): Option.Option<typeof Refusal.Type> => {
            const id = getContainer(place);
            const { accept, capacity = Infinity } = getZone(place);
            const isAccepted = ids.length === 0 ? carriedTypes.some((type) => accept?.includes(type) === true) : carriedTypes.every((type) => accept?.includes(type) ?? isLocal(payload));
            const arriving = ids.length - (operation === 'copy' ? 0 : (indicesByList[id]?.length ?? 0));
            const size = (lists[id]?.length ?? 0) + (ids.length === 0 ? 1 : arriving);
            const isFilling = Place.guards.Between(place) || (Place.guards.On(place) && place.side === 'center');
            return Option.firstSomeOf([
                isAccepted ? Option.none() : Option.some(Refusal.cases.Type.make({})),
                listAncestors(id).some((ancestor) => carriedIds.has(ancestor)) ? Option.some(Refusal.cases.Inside.make({})) : Option.none(),
                isFilling && size > capacity && (arriving > 0 || ids.length === 0) ? Option.some(Refusal.cases.Full.make({ capacity })) : Option.none(),
            ]);
        };
        const listRefusals = MutableHashMap.empty<string, ReturnType<typeof refuseContainer>>();
        const refuseList = (place: typeof Place.cases.Between.Type) =>
            MutableHashMap.get(listRefusals, place.list).pipe(
                Option.getOrElse(() => {
                    const refusedList = refuseContainer(place);
                    MutableHashMap.set(listRefusals, place.list, refusedList);
                    return refusedList;
                }),
            );
        const isShifted = ({ list, before }: typeof Place.cases.Between.Type): boolean => {
            const insertion = (before === null ? undefined : positions.get(before)?.index) ?? lists[list]?.length ?? 0;
            const leaving = operation === 'move' ? (indicesByList[list] ?? []) : [];
            return pins[list]?.some(({ index, isLast }) => ((isLast ? insertion > index : insertion <= index) ? Number.max(1, ids.length) : 0) !== leaving.filter((left) => (isLast ? left.index > index : left.index < index)).length) === true;
        };
        return (place: typeof Place.Type): Option.Option<typeof Refusal.Type> =>
            Option.firstSomeOf([refused.length === 0 ? Option.none() : HashMap.get(reasons, withoutPosition(place)), Place.guards.Between(place) ? refuseList(place) : refuseContainer(place), Place.guards.Between(place) && isShifted(place) ? Option.some(Refusal.cases.Pinned.make({})) : Option.none()]);
    });

    const refusal = (payload: typeof Payload.Type, place: typeof Place.Type, operation?: typeof Operation.Type): Option.Option<typeof Refusal.Type> => getRefuse(payload, operation)(place);

    // --- [PLACES]

    const listPlaces = (list: string, isCarried: (id: string) => boolean): readonly (typeof Place.Type)[] => {
        const { onto = [], indent } = getListZone(list);
        const listNested = (id: string) => (HashSet.has(closed, id) ? [between(id)] : listPlaces(id, isCarried));
        const ids = (lists[list] ?? []).filter((id) => !isCarried(id));
        return [...ids.flatMap((id) => [between(list, id), ...(onto.includes(types[id] ?? '') ? [Place.cases.On.make({ id, side: 'center' })] : []), ...(indent !== undefined && isList(id) && positions.get(id)?.list === list ? listNested(id) : [])]), between(list)];
    };

    const places = memoizeByOperation((payload, operation): readonly Array.NonEmptyReadonlyArray<typeof Place.Type>[] => {
        const isCarried = getCarried(payload);
        const refuse = getRefuse(payload, operation);
        const names = Array.dedupe([...Record.keys(lists).filter((list) => !positions.has(list) || !isTree(positions.get(list)?.list ?? '')), ...Record.keys(zones)]);
        const unlistedIds = Record.keys(types).filter((id) => !positions.has(id) && !isList(id) && zones[id] === undefined);
        return names
            .map((name) => {
                const { onto = [], sides = [], surface } = zones[name] ?? {};
                const offered = [
                    ...(isList(name) ? listPlaces(name, isCarried) : []),
                    ...unlistedIds.filter((id) => onto.includes(types[id] ?? '')).map((id) => Place.cases.On.make({ id, side: 'center' })),
                    ...sides.map((side) => Place.cases.On.make({ id: name, side })),
                    ...(surface === undefined ? [] : [Place.cases.At.make({ id: name, ...snapToSurface(surface, { x: 0, y: 0 }) })]),
                ];
                return (offered.length === 0 ? [Place.cases.On.make({ id: name, side: 'center' })] : offered).filter((place) => Option.isNone(refuse(place)));
            })
            .flatMap((offered) => (Array.isReadonlyArrayNonEmpty(offered) ? [offered] : []));
    });

    const findNested = (payload: typeof Payload.Type, place: typeof Place.Type) => {
        const isCarried = getCarried(payload);
        const { list = '', before = null } = Place.guards.Between(place) ? place : {};
        const siblings = (lists[list] ?? []).filter((id) => !isCarried(id));
        const previous = siblings.at(before === null ? -1 : siblings.indexOf(before) - 1);
        const isFirst = before !== null && siblings.indexOf(before) === 0;
        const parent = isTree(list) ? positions.get(list)?.list : undefined;
        return { ...(previous !== undefined && !isFirst && isTree(list) && isList(previous) && { indent: between(previous) }), ...(parent !== undefined && { outdent: between(parent, findNext(list, isCarried)) }) };
    };

    const step = (payload: typeof Payload.Type, place: typeof Place.Type, to: 'next' | 'previous' | 'first' | 'last' | 'indent' | 'outdent' | 'nextZone' | 'previousZone', operation?: typeof Operation.Type): typeof Place.Type => {
        const groups = places(payload, operation);
        const group = groups.findIndex((candidates) => candidates.some((other) => isSame(other, place)));
        const siblings = groups[group] ?? [];
        const index = siblings.findIndex((other) => isSame(other, place));
        const nested = to === 'indent' || to === 'outdent' ? findNested(payload, place)[to] : undefined;
        const targets = { indent: nested, outdent: nested, next: siblings[index + 1], previous: siblings.slice(0, Number.max(0, index)).at(-1), first: siblings[0], last: siblings.at(-1), nextZone: groups[group + 1]?.[0], previousZone: groups.slice(0, Number.max(0, group)).at(-1)?.[0] };
        return targets[to] !== undefined && Option.isNone(refusal(payload, targets[to], operation)) ? targets[to] : place;
    };

    // --- [LOCATING]

    const locateInTree = (payload: typeof Payload.Type, area: Area, { indent = 1, edge = 0.25 }: typeof Zone.Type): typeof Place.Type => {
        const { zone, rows, hoveredId, point, box, rtl, dragged, travel } = area;
        const isCarried = getCarried(payload);
        const insertion = findInsertion(rows, ({ top, bottom }) => point.y >= (top + bottom) / 2);
        const next = rows.find((row, index) => index >= insertion && !isCarried(row.id))?.id;
        const previous = rows.findLast((row, index) => index < insertion && !isCarried(row.id))?.id;
        const folder = Option.filter(hoveredId, (id) => {
            const rect = isList(id) && !isCarried(id) ? rows.find((row) => row.id === id)?.rect() : undefined;
            return rect !== undefined && Number.between(fractionOf(point.y, rect.top, rect.bottom), { minimum: edge, maximum: 1 - edge });
        });
        const upper = previous === undefined ? [zone] : listAncestors(previous);
        const lower = next === undefined ? [zone] : listAncestors(next);
        const isOpened = lower[1] === previous || (previous !== undefined && !HashSet.has(closed, previous) && lists[previous]?.every(isCarried) === true);
        const getDepth = (ancestry: readonly string[]) => Number.max(0, ancestry.length - 2);
        const isOwn = isLocal(payload) && listAncestors(dragged.id).at(-1) === zone;
        const requestedDepth = isOwn ? getDepth(listAncestors(dragged.id)) + Math.round(travel / indent) : Math.floor((rtl ? box.right - point.x : point.x - box.left) / indent);
        const depth = Number.clamp(requestedDepth, { minimum: getDepth(lower), maximum: getDepth(upper) + (isOpened ? 1 : 0) });
        const list = upper.at(-depth - 1) ?? zone;
        return Option.match(folder, { onNone: () => between(list, lower.length > 1 && getDepth(lower) === depth ? next : undefined), onSome: (id) => between(id) });
    };

    const locateInList = (payload: typeof Payload.Type, area: Area): typeof Place.Type => {
        const { zone, rows, dragged, hoveredId } = area;
        const isCarried = getCarried(payload);
        const source = isLocal(payload) ? rows.findIndex(({ id }) => id === dragged.id) : -1;
        const hovered = Option.match(hoveredId, { onNone: () => source, onSome: (id) => rows.findIndex((row) => row.id === id) });
        const flow = readFlow(area, hovered);
        const insertion = flow === 'wrapped' ? findWrappedInsertion(area, source) : findLineInsertion(area, flow, source);
        const next = rows.find((row, index) => index >= insertion && !isCarried(row.id))?.id;
        const last = rows.at(-1)?.id;
        return between(zone, next ?? (last === undefined ? undefined : findNext(last, isCarried)));
    };

    const snapCorner = (id: string, position: Point, extent: Point): typeof Place.cases.At.Type => {
        const { surface = {} } = zones[id] ?? {};
        return Place.cases.At.make({ id, ...snapToSurface(surface, toSurfaceUnits(surface, position, extent)) });
    };

    const locateInZone = (payload: typeof Payload.Type, area: Area): typeof Place.Type => {
        const { zone, hoveredId, rows, point, dragged, scroll, extent } = area;
        const rules = zones[zone] ?? {};
        const { onto = [], sides = [], edge = 0.25, surface, indent } = rules;
        const isCarried = getCarried(payload);
        const hoveredItem = Option.filter(hoveredId, (id) => {
            const rect = rows.find((row) => row.id === id)?.rect();
            const isMiddle = !positions.has(id) || (rect !== undefined && Number.between(fractionOf(point.y, rect.top, rect.bottom), { minimum: edge, maximum: 1 - edge }));
            return onto.includes(types[id] ?? '') && !isCarried(id) && isMiddle;
        });
        const locateListed = indent === undefined ? locateInList : locateInTree;
        const locateSide = () => Place.cases.On.make({ id: zone, side: Option.getOrElse(findNearestSide(sides, edge, area), () => 'center' as const) });
        const locateUnlisted = () => (surface === undefined ? locateSide() : snapCorner(zone, { x: dragged.rect.left + scroll.x, y: dragged.rect.top + scroll.y }, extent));
        return Option.match(hoveredItem, { onNone: () => (isList(zone) ? locateListed(payload, area, rules) : locateUnlisted()), onSome: (id) => Place.cases.On.make({ id, side: 'center' }) });
    };

    return {
        payload: (id: string): Option.Option<typeof Payload.Type> => {
            const candidates = HashSet.has(selected, id) ? selected : HashSet.make(id);
            const isMovable = (other: string) => HashSet.has(candidates, other) && !HashSet.has(still, other) && !HashSet.has(pinned, other);
            const listedIds = Record.keys(lists)
                .filter((list) => !positions.has(list))
                .flatMap(listDescendants);
            const ids = Array.dedupe([...listedIds, ...candidates]).filter((other) => isMovable(other) && !listAncestors(other).slice(1).some(isMovable));
            const from = positions.get(id)?.list ?? null;
            return isMovable(id) && (from === null ? undefined : getListZone(from).operations)?.length !== 0 ? Option.some(Payload.make({ ids, activeId: listAncestors(id).find((other) => ids.includes(other)) ?? id, types: Array.dedupe(ids.map((other) => types[other] ?? '')), from })) : Option.none();
        },
        retain: (payload: typeof Payload.Type): Option.Option<typeof Payload.Type> => {
            const ids = payload.from === null ? payload.ids : payload.ids.filter((id) => positions.has(id));
            const activeId = payload.activeId !== null && ids.includes(payload.activeId) ? payload.activeId : (ids[0] ?? null);
            const retained = ids.length === payload.ids.length ? payload : Payload.make({ ids, activeId, types: Array.dedupe(ids.map((id) => types[id] ?? '')), from: payload.from });
            return ids.length === 0 && payload.ids.length > 0 ? Option.none() : Option.some(retained);
        },
        origin: (payload: typeof Payload.Type, id: string): Option.Option<typeof Place.Type> => Option.map(Option.fromUndefinedOr(positions.get(id)), ({ list }) => between(list, findNext(id, getCarried(payload)))),
        operations: ({ from }: typeof Payload.Type): readonly (typeof Operation.Type)[] => (from === null ? undefined : getListZone(from).operations) ?? Operation.literals,
        snapCorner,
        moveBy: ({ id, x, y }: typeof Place.cases.At.Type, offset: Point): typeof Place.Type => {
            const { surface = {} } = zones[id] ?? {};
            const size = getStep(surface);
            return Place.cases.At.make({ id, ...snapToSurface(surface, { x: x + offset.x * (size.x || 1), y: y + offset.y * (size.y || 1) }) });
        },
        refusal,
        accepts: (payload: typeof Payload.Type, place: typeof Place.Type, operation?: typeof Operation.Type): boolean => (!Place.guards.Between(place) || (isList(place.list) && (place.before === null || positions.get(place.before)?.list === place.list))) && Option.isNone(refusal(payload, place, operation)),
        places,
        step,
        replaceMissing: (place: typeof Place.Type, isListed: (id: string) => boolean): typeof Place.Type =>
            Place.guards.Between(place) && place.before !== null && !isListed(place.before)
                ? between(
                      place.list,
                      findNext(place.before, (id) => !isListed(id)),
                  )
                : place,
        isListed: (id: string): boolean => positions.has(id),
        locate: (payload: typeof Payload.Type, area: Area, operation?: typeof Operation.Type) => {
            const place = locateInZone(payload, area);
            const reason = refusal(payload, place, operation);
            const refusedRow = Option.filter(Option.isSome(reason) ? area.hoveredId : Option.none(), (id) => !getCarried(payload)(id));
            const isOpen = !isList(area.zone) && zones[area.zone]?.surface === undefined && zones[area.zone]?.sides === undefined;
            return {
                place: Option.getOrElse(
                    Option.map(refusedRow, (id) => Place.cases.On.make({ id, side: 'center' })),
                    () => place,
                ),
                refusal: reason,
                isOpen,
            };
        },
    };
};

// --- [CHANGES]

const apply = <A>(
    lists: Record.ReadonlyRecord<string, readonly A[]>,
    { payload, place, operation }: Drop,
    { key, copy, bring, trades = false }: { readonly key: (item: A) => string; readonly copy?: (item: A) => A; readonly bring?: (id: string) => A | undefined; readonly trades?: boolean },
): Record.ReadonlyRecord<string, readonly A[]> => {
    const items = new Map(
        Record.values(lists)
            .flat()
            .map((item) => [key(item), item] as const),
    );
    const carried = new Set(payload.ids);
    const insert = ({ list, before }: typeof Place.cases.Between.Type) => {
        const moving = payload.ids.flatMap((id) => {
            const item = items.get(id);
            const inserted = operation === 'copy' && item !== undefined ? copy?.(item) : item;
            return Array.fromNullishOr(item === undefined ? bring?.(id) : inserted);
        });
        const rest = operation === 'move' ? Record.map(lists, (entries) => entries.filter((item) => !carried.has(key(item)))) : lists;
        const siblings = rest[list];
        const index = before === null ? siblings?.length : siblings?.findIndex((item) => key(item) === before);
        const isStale = siblings === undefined || index === undefined || index < 0 || moving.length < payload.ids.length || operation === 'link';
        return isStale ? lists : { ...rest, [list]: siblings.toSpliced(index, 0, ...moving) };
    };
    const trade = (id: string) => {
        const [from = ''] = payload.ids;
        const source = items.get(from);
        const other = items.get(id);
        return source === undefined || other === undefined || payload.ids.length > 1 ? lists : Record.map(lists, (entries) => entries.map((item) => ({ [from]: other, [id]: source })[key(item)] ?? item));
    };
    return Place.match(place, { Between: insert, On: ({ id }) => (trades ? trade(id) : lists), At: () => lists });
};

const DragPlacement = {
    Board,
    Operation,
    Payload,
    Place,
    Refusal,
    of: createRules,
    locate: <A extends Area & { readonly rules: ReturnType<typeof createRules>; readonly isForeign?: boolean }>(
        payload: typeof Payload.Type,
        areas: readonly A[],
        operation?: typeof Operation.Type,
    ): Option.Option<{ readonly area: A; readonly place: typeof Place.Type; readonly refusal: Option.Option<typeof Refusal.Type> }> => {
        const locations = areas.map((area) => ({ area, ...area.rules.locate(payload, area, operation) })).filter(({ area, refusal }) => area.isForeign !== true || !Option.exists(refusal, Refusal.guards.Type));
        const [hovered, nearby] = Array.partition(locations, (location) => (location.area.isUnderPointer ? Result.succeed(location) : Result.fail(location)));
        const ordered = hovered[0]?.isOpen === true ? [...nearby, ...hovered] : [...hovered, ...nearby];
        return Option.fromUndefinedOr(ordered.find((location) => Option.isNone(location.refusal)) ?? ordered[0]);
    },
    isSame,
    apply,
    position: (lists: (typeof Board.Type)['lists'], { payload, place, operation }: Drop): Option.Option<{ readonly position: number; readonly count: number }> => {
        const ids = Place.guards.Between(place) ? apply(lists, { payload, place, operation }, { key: String, copy: String, bring: String })[place.list] : undefined;
        const before = Place.guards.Between(place) && place.before !== null ? ids?.indexOf(place.before) : ids?.length;
        return Option.map(
            Option.filter(Option.fromUndefinedOr(ids), () => before !== -1),
            ({ length }) => ({ position: (before ?? length) - payload.ids.length + 1, count: length }),
        );
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { DragPlacement };
