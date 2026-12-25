import { Array, Equal, HashMap, HashSet, Number, Option, Order, Record, Result, Schema, Struct } from 'effect';
import { Boxes } from '#/boxes';

// --- [VALUES] --------------------------------------------------------------------------

const lines = { block: { start: 'top', end: 'bottom', sign: 1 }, raised: { start: 'bottom', end: 'top', sign: -1 }, inline: { start: 'left', end: 'right', sign: 1 }, mirrored: { start: 'right', end: 'left', sign: -1 } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Side = Schema.Literals(['center', 'top', 'bottom', 'inline-start', 'inline-end']);

const Operation = Schema.Literals(['move', 'copy', 'link']);

const Place = Schema.TaggedUnion({ Between: { list: Schema.String, before: Schema.NullOr(Schema.String) }, On: { id: Schema.String, side: Side }, At: { id: Schema.String, x: Schema.Finite, y: Schema.Finite } });

const Payload = Schema.Struct({ ids: Schema.Array(Schema.String), held: Schema.NullOr(Schema.String), types: Schema.Array(Schema.String), from: Schema.NullOr(Schema.String) });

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
    surface: Schema.optional(Schema.Struct({ ...Struct.Record(['grid', 'parts'], Schema.optionalKey(Schema.Struct({ x: Length, y: Length }))), within: Schema.optionalKey(Schema.Struct(Struct.Record(['left', 'top', 'right', 'bottom'], Schema.Finite))) })),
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
    readonly under: Option.Option<string>;
    readonly box: Rect;
    readonly rtl: boolean;
    readonly line: { readonly axis: 'inline' | 'block'; readonly isReversed: boolean };
    readonly point: Point;
    readonly isUnderPointer: boolean;
    readonly held: { readonly id: string; readonly rect: Rect };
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

const spot = (place: typeof Place.Type): typeof Place.Type => (Place.guards.At(place) ? Place.cases.At.make({ id: place.id, x: 0, y: 0 }) : place);

const isSame = (one: typeof Place.Type, other: typeof Place.Type): boolean => Equal.equals(spot(one), spot(other));

// --- [GEOMETRY]

const share = (value: number, start: number, end: number) => (end > start ? (value - start) / (end - start) : 0);

const firstAfter = (rows: Area['rows'], passes: (rect: Rect, index: number) => boolean): number => {
    const search = (low: number, high: number): number => {
        const middle = Math.floor((low + high) / 2);
        const rect = low < high ? rows[middle]?.rect() : undefined;
        const [from, to] = rect !== undefined && passes(rect, middle) ? [middle + 1, high] : [low, middle];
        return rect === undefined ? low : search(from, to);
    };
    return search(0, rows.length);
};

const flowOf = ({ rows, line }: Area, index: number): 'block' | 'inline' | 'wrapped' => {
    const rectAt = (position: number) => rows[position]?.rect();
    const isBeside = (one: Rect | undefined, other: Rect | undefined) => one !== undefined && other !== undefined && Boxes.sameRow(one, other);
    const isInline = rows.length === 1 ? line.axis === 'inline' : [0, index - 1, index].some((first) => isBeside(rectAt(first), rectAt(first + 1)));
    const flow = rows.length < 2 || isBeside(rectAt(0), rectAt(rows.length - 1)) ? 'inline' : 'wrapped';
    return isInline ? flow : 'block';
};

const lineIndex = (area: Area, flow: 'block' | 'inline', source: number): number => {
    const { rows, held, rtl, line } = area;
    const { start, end, sign } = lines[({ inline: rtl === line.isReversed ? 'inline' : 'mirrored', block: line.isReversed ? 'raised' : 'block' } as const)[flow]];
    const sourceRect = rows[source]?.rect();
    const gap = sourceRect === undefined ? 0 : ((rows[source + 1]?.rect()[start] ?? sourceRect[end]) - sourceRect[start]) * sign;
    return firstAfter(rows, (rect, index) => held.rect[start] * sign + (source >= 0 && index > source ? gap : 0) >= ((rect[start] + rect[end]) / 2) * sign);
};

const wrappedIndex = ({ rows, point, rtl, under, line: { isReversed } }: Area, source: number): number => {
    const line = firstAfter(rows, ({ bottom }) => bottom <= point.y);
    const first = rows[line]?.rect();
    const beside = first === undefined ? [] : Array.takeWhile(rows.slice(line), (row) => Boxes.sameRow(row.rect(), first));
    const nearest = Array.match(beside, {
        onEmpty: () => -1,
        onNonEmpty: (cells) =>
            rows.indexOf(
                Array.min(
                    cells,
                    Order.combine(
                        Order.mapInput(Number.Order, (row: (typeof cells)[number]) => Math.abs(Number.clamp(point.x, { minimum: row.rect().left, maximum: row.rect().right }) - point.x)),
                        Order.mapInput(Order.Boolean, (row: (typeof cells)[number]) => row.rect().right <= point.x),
                    ),
                ),
            ),
    });
    const hovered = Option.match(under, { onNone: () => nearest, onSome: (id) => rows.findIndex((row) => row.id === id) });
    const rect = rows[hovered]?.rect();
    const isPast = source >= 0 ? hovered >= source : rect !== undefined && point.x > (rect.left + rect.right) / 2 === (rtl === isReversed);
    return hovered < 0 ? rows.length : hovered + (isPast ? 1 : 0);
};

const sideOf = (sides: readonly (typeof Side.Type)[], edge: number, { point, box, rtl }: Area): Option.Option<typeof Side.Type> => {
    const x = share(point.x, box.left, box.right);
    const y = share(point.y, box.top, box.bottom);
    const distances = { 'inline-start': rtl ? 1 - x : x, 'inline-end': rtl ? x : 1 - x, top: y, bottom: 1 - y, center: edge };
    return Array.match(sides, {
        onEmpty: Option.none,
        onNonEmpty: (offered) =>
            Option.some(
                Array.min(
                    offered,
                    Order.mapInput(Number.Order, (side: typeof Side.Type) => distances[side]),
                ),
            ),
    });
};

const unitOf = ({ grid, parts }: Surface): Point => (parts === undefined ? (grid ?? { x: 0, y: 0 }) : { x: 1, y: 1 });

const cornerOf = (surface: Surface, { x, y }: Point): Point => {
    const { parts = { x: Infinity, y: Infinity }, within = { left: parts.x < Infinity ? 0 : -Infinity, top: parts.y < Infinity ? 0 : -Infinity, right: parts.x - 1, bottom: parts.y - 1 } } = surface;
    const unit = unitOf(surface);
    const snap = (value: number, step: number, minimum: number, maximum: number) => Number.clamp(step > 0 ? Math.round(value / step) * step : value, { minimum, maximum });
    return { x: snap(x, unit.x, within.left, within.right), y: snap(y, unit.y, within.top, within.bottom) };
};

const countOf = ({ parts }: Surface, { x, y }: Point, extent: Point): Point => (parts === undefined ? { x, y } : { x: (x / extent.x) * parts.x, y: (y / extent.y) * parts.y });

// --- [BOARD]

const rulesOf = ({ lists, types = {}, zones = {}, selected = HashSet.empty(), still = HashSet.empty(), pinned = HashSet.empty(), closed = HashSet.empty(), refused = [] }: typeof Board.Type) => {
    const reasons = HashMap.fromIterable(refused.map(({ place, refusal: reason }) => [spot(place), reason] as const));
    const homes = new Map(Record.toEntries(lists).flatMap(([list, ids]) => ids.map((id, index) => [id, { list, index }] as const)));
    const lineage = (start: string): readonly string[] =>
        Array.unfold({ id: Option.some(start), visited: HashSet.empty<string>() }, ({ id, visited }) =>
            Option.map(
                Option.filter(id, (current) => !HashSet.has(visited, current)),
                (current) => [current, { id: Option.fromUndefinedOr(homes.get(current)?.list), visited: HashSet.add(visited, current) }] as const,
            ),
        );
    const zoneOf = (id: string): typeof Zone.Type =>
        Option.getOrElse(
            Array.findFirst(lineage(id), (ancestor, index) => Option.filter(Option.fromUndefinedOr(zones[ancestor]), ({ indent }) => index === 0 || indent !== undefined)),
            () => ({}),
        );
    const isTree = (list: string) => zoneOf(list).indent !== undefined;
    const isFolder = (id: string) => Record.has(lists, id);
    const isHere = ({ from }: typeof Payload.Type) => from === null || isFolder(from);
    const isCarried = (payload: typeof Payload.Type) => {
        const carried = new Set(isHere(payload) ? payload.ids : []);
        return (id: string) => carried.has(id) || (isFolder(id) || isTree(homes.get(id)?.list ?? '') ? lineage(id).some((ancestor) => carried.has(ancestor)) : false);
    };
    const following = (id: string, isGone: (id: string) => boolean): string | undefined => {
        const home = homes.get(id);
        return home && lists[home.list]?.find((other, index) => index > home.index && !isGone(other));
    };
    const descend = (list: string): readonly string[] => (lists[list] ?? []).flatMap((id) => [id, ...(isFolder(id) && homes.get(id)?.list === list ? descend(id) : [])]);

    // --- [REFUSAL]

    const rulesAt = (place: typeof Place.Type): typeof Zone.Type => {
        const target = Place.guards.Between(place) ? place.list : place.id;
        const loose = () => Record.values(zones).find(({ onto = [] }) => onto.includes(types[target] ?? ''));
        return zones[target] ?? (Place.guards.Between(place) || homes.has(target) ? zoneOf(target) : loose()) ?? {};
    };

    const pins = Record.map(lists, (ids) => {
        const isPinned = (id: string) => HashSet.has(pinned, id);
        const trailing = Array.takeWhile(ids.toReversed(), isPinned).length;
        return HashSet.isEmpty(pinned) ? [] : ids.flatMap((id, index) => (isPinned(id) ? [{ index, isLast: trailing < ids.length && index >= ids.length - trailing }] : []));
    });

    const isShifted = (payload: typeof Payload.Type, { list, before }: typeof Place.cases.Between.Type, operation: typeof Operation.Type): boolean => {
        const insertion = (before === null ? undefined : homes.get(before)?.index) ?? lists[list]?.length ?? 0;
        const leaving = operation === 'move' && isHere(payload) ? payload.ids.flatMap((id) => Array.fromNullishOr(homes.get(id)).flatMap((home) => (home.list === list ? [home.index] : []))) : [];
        const arriving = Number.max(1, payload.ids.length);
        return pins[list]?.some(({ index, isLast }) => ((isLast ? insertion > index : insertion <= index) ? arriving : 0) !== leaving.filter((left) => (isLast ? left > index : left < index)).length) === true;
    };

    const refusal = (payload: typeof Payload.Type, place: typeof Place.Type, operation: typeof Operation.Type = 'move'): Option.Option<typeof Refusal.Type> => {
        const { accept, capacity = Infinity } = rulesAt(place);
        const { ids, types: carried } = payload;
        const target = Place.guards.Between(place) ? place.list : place.id;
        const isAccepted = ids.length === 0 ? carried.some((type) => accept?.includes(type) === true) : carried.every((type) => accept?.includes(type) ?? isHere(payload));
        const arriving = operation === 'copy' || !isHere(payload) ? ids.length : ids.filter((id) => homes.get(id)?.list !== target).length;
        const size = (lists[target]?.length ?? 0) + (ids.length === 0 ? 1 : arriving);
        const isFilling = Place.guards.Between(place) || (Place.guards.On(place) && place.side === 'center');
        return Option.firstSomeOf([
            HashMap.get(reasons, spot(place)),
            isAccepted ? Option.none() : Option.some(Refusal.cases.Type.make({})),
            isHere(payload) && lineage(target).some((id) => ids.includes(id)) ? Option.some(Refusal.cases.Inside.make({})) : Option.none(),
            isFilling && size > capacity && (arriving > 0 || ids.length === 0) ? Option.some(Refusal.cases.Full.make({ capacity })) : Option.none(),
            Place.guards.Between(place) && isShifted(payload, place, operation) ? Option.some(Refusal.cases.Pinned.make({})) : Option.none(),
        ]);
    };

    // --- [PLACES]

    const gaps = (list: string, isGone: (id: string) => boolean): readonly (typeof Place.Type)[] => {
        const { onto = [], indent } = zoneOf(list);
        const inside = (id: string) => (HashSet.has(closed, id) ? [between(id)] : gaps(id, isGone));
        const ids = (lists[list] ?? []).filter((id) => !isGone(id));
        return [...ids.flatMap((id) => [between(list, id), ...(onto.includes(types[id] ?? '') ? [Place.cases.On.make({ id, side: 'center' })] : []), ...(indent !== undefined && isFolder(id) && homes.get(id)?.list === list ? inside(id) : [])]), between(list)];
    };

    const places = (payload: typeof Payload.Type, operation: typeof Operation.Type = 'move'): readonly Array.NonEmptyReadonlyArray<typeof Place.Type>[] => {
        const isGone = isCarried(payload);
        const names = Array.dedupe([...Record.keys(lists).filter((list) => !homes.has(list) || !isTree(homes.get(list)?.list ?? '')), ...Record.keys(zones)]);
        const loose = Record.keys(types).filter((id) => !homes.has(id) && !isFolder(id) && zones[id] === undefined);
        return names
            .map((name) => {
                const { onto = [], sides = [], surface } = zones[name] ?? {};
                const offered = [
                    ...(isFolder(name) ? gaps(name, isGone) : []),
                    ...loose.filter((id) => onto.includes(types[id] ?? '')).map((id) => Place.cases.On.make({ id, side: 'center' })),
                    ...sides.map((side) => Place.cases.On.make({ id: name, side })),
                    ...(surface === undefined ? [] : [Place.cases.At.make({ id: name, ...cornerOf(surface, { x: 0, y: 0 }) })]),
                ];
                return (offered.length === 0 ? [Place.cases.On.make({ id: name, side: 'center' })] : offered).filter((place) => Option.isNone(refusal(payload, place, operation)));
            })
            .flatMap((offered) => (Array.isReadonlyArrayNonEmpty(offered) ? [offered] : []));
    };

    const nested = (payload: typeof Payload.Type, place: typeof Place.Type) => {
        const isGone = isCarried(payload);
        const { list = '', before = null } = Place.guards.Between(place) ? place : {};
        const siblings = (lists[list] ?? []).filter((id) => !isGone(id));
        const above = siblings.at(before === null ? -1 : siblings.indexOf(before) - 1);
        const isFirst = before !== null && siblings.indexOf(before) === 0;
        const outer = isTree(list) ? homes.get(list)?.list : undefined;
        return { ...(above !== undefined && !isFirst && isTree(list) && isFolder(above) && { indent: between(above) }), ...(outer !== undefined && { outdent: between(outer, following(list, isGone)) }) };
    };

    const step = (payload: typeof Payload.Type, place: typeof Place.Type, to: 'next' | 'previous' | 'first' | 'last' | 'indent' | 'outdent' | 'nextZone' | 'previousZone', operation: typeof Operation.Type = 'move'): typeof Place.Type => {
        const groups = places(payload, operation);
        const group = groups.findIndex((candidates) => candidates.some((other) => isSame(other, place)));
        const line = groups[group] ?? [];
        const index = line.findIndex((other) => isSame(other, place));
        const isOpen = (target: typeof Place.Type | undefined) => target !== undefined && Option.isNone(refusal(payload, target, operation));
        const target = { indent: undefined, outdent: undefined, ...nested(payload, place), next: line[index + 1], previous: line.slice(0, Number.max(0, index)).at(-1), first: line[0], last: line.at(-1), nextZone: groups[group + 1]?.[0], previousZone: groups.slice(0, Number.max(0, group)).at(-1)?.[0] }[to];
        return (isOpen(target) ? target : undefined) ?? place;
    };

    // --- [LOCATING]

    const inTree = (payload: typeof Payload.Type, area: Area, { indent = 1, edge = 0.25 }: typeof Zone.Type): typeof Place.Type => {
        const { zone, rows, under, point, box, rtl, held, travel } = area;
        const isGone = isCarried(payload);
        const insertion = firstAfter(rows, ({ top, bottom }) => point.y >= (top + bottom) / 2);
        const next = rows.find((row, index) => index >= insertion && !isGone(row.id))?.id;
        const previous = rows.findLast((row, index) => index < insertion && !isGone(row.id))?.id;
        const folder = Option.filter(under, (id) => {
            const rect = isFolder(id) && !isGone(id) ? rows.find((row) => row.id === id)?.rect() : undefined;
            return rect !== undefined && Number.between(share(point.y, rect.top, rect.bottom), { minimum: edge, maximum: 1 - edge });
        });
        const upper = previous === undefined ? [zone] : lineage(previous);
        const lower = next === undefined ? [zone] : lineage(next);
        const isOpened = lower[1] === previous || (previous !== undefined && !HashSet.has(closed, previous) && lists[previous]?.every(isGone) === true);
        const depthOf = (line: readonly string[]) => Number.max(0, line.length - 2);
        const isOwn = isHere(payload) && lineage(held.id).at(-1) === zone;
        const requestedDepth = isOwn ? depthOf(lineage(held.id)) + Math.round(travel / indent) : Math.floor((rtl ? box.right - point.x : point.x - box.left) / indent);
        const depth = Number.clamp(requestedDepth, { minimum: depthOf(lower), maximum: depthOf(upper) + (isOpened ? 1 : 0) });
        const list = upper.at(-depth - 1) ?? zone;
        return Option.match(folder, { onNone: () => between(list, lower.length > 1 && depthOf(lower) === depth ? next : undefined), onSome: (id) => between(id) });
    };

    const inList = (payload: typeof Payload.Type, area: Area): typeof Place.Type => {
        const { zone, rows, held, under } = area;
        const isGone = isCarried(payload);
        const source = isHere(payload) ? rows.findIndex(({ id }) => id === held.id) : -1;
        const hovered = Option.match(under, { onNone: () => source, onSome: (id) => rows.findIndex((row) => row.id === id) });
        const flow = flowOf(area, hovered);
        const insertion = flow === 'wrapped' ? wrappedIndex(area, source) : lineIndex(area, flow, source);
        const next = rows.find((row, index) => index >= insertion && !isGone(row.id))?.id;
        const last = rows.at(-1)?.id;
        return between(zone, next ?? (last === undefined ? undefined : following(last, isGone)));
    };

    const snapCorner = (id: string, position: Point, extent: Point): typeof Place.cases.At.Type => {
        const { surface = {} } = zones[id] ?? {};
        return Place.cases.At.make({ id, ...cornerOf(surface, countOf(surface, position, extent)) });
    };

    const placeIn = (payload: typeof Payload.Type, area: Area): typeof Place.Type => {
        const { zone, under, rows, point, held, scroll, extent } = area;
        const rules = zones[zone] ?? {};
        const { onto = [], sides = [], edge = 0.25, surface, indent } = rules;
        const isGone = isCarried(payload);
        const landed = Option.filter(under, (id) => {
            const rect = rows.find((row) => row.id === id)?.rect();
            const isMiddle = !homes.has(id) || (rect !== undefined && Number.between(share(point.y, rect.top, rect.bottom), { minimum: edge, maximum: 1 - edge }));
            return onto.includes(types[id] ?? '') && !isGone(id) && isMiddle;
        });
        const list = indent === undefined ? inList : inTree;
        const itself = () => Place.cases.On.make({ id: zone, side: Option.getOrElse(sideOf(sides, edge, area), () => 'center' as const) });
        const free = () => (surface === undefined ? itself() : snapCorner(zone, { x: held.rect.left + scroll.x, y: held.rect.top + scroll.y }, extent));
        return Option.match(landed, { onNone: () => (isFolder(zone) ? list(payload, area, rules) : free()), onSome: (id) => Place.cases.On.make({ id, side: 'center' }) });
    };

    return {
        payload: (id: string): Option.Option<typeof Payload.Type> => {
            const candidates = HashSet.has(selected, id) ? selected : HashSet.make(id);
            const moves = (other: string) => HashSet.has(candidates, other) && !HashSet.has(still, other) && !HashSet.has(pinned, other);
            const listedIds = Record.keys(lists)
                .filter((list) => !homes.has(list))
                .flatMap(descend);
            const ids = Array.dedupe([...listedIds, ...candidates]).filter((other) => moves(other) && !lineage(other).slice(1).some(moves));
            const from = homes.get(id)?.list ?? null;
            return moves(id) && (from === null ? undefined : zoneOf(from).operations)?.length !== 0 ? Option.some(Payload.make({ ids, held: lineage(id).find((other) => ids.includes(other)) ?? id, types: Array.dedupe(ids.map((other) => types[other] ?? '')), from })) : Option.none();
        },
        retain: (payload: typeof Payload.Type): Option.Option<typeof Payload.Type> => {
            const ids = payload.from === null ? payload.ids : payload.ids.filter((id) => homes.has(id));
            const held = payload.held !== null && ids.includes(payload.held) ? payload.held : (ids[0] ?? null);
            const retained = ids.length === payload.ids.length ? payload : Payload.make({ ids, held, types: Array.dedupe(ids.map((id) => types[id] ?? '')), from: payload.from });
            return ids.length === 0 && payload.ids.length > 0 ? Option.none() : Option.some(retained);
        },
        origin: (payload: typeof Payload.Type, id: string): Option.Option<typeof Place.Type> => Option.map(Option.fromUndefinedOr(homes.get(id)), ({ list }) => between(list, following(id, isCarried(payload)))),
        operations: ({ from }: typeof Payload.Type): readonly (typeof Operation.Type)[] => (from === null ? undefined : zoneOf(from).operations) ?? Operation.literals,
        snapCorner,
        moveBy: ({ id, x, y }: typeof Place.cases.At.Type, offset: Point): typeof Place.Type => {
            const { surface = {} } = zones[id] ?? {};
            const unit = unitOf(surface);
            return Place.cases.At.make({ id, ...cornerOf(surface, { x: x + offset.x * (unit.x || 1), y: y + offset.y * (unit.y || 1) }) });
        },
        refusal,
        places,
        step,
        locate: (payload: typeof Payload.Type, areas: readonly Area[], operation: typeof Operation.Type = 'move'): { readonly place: Option.Option<typeof Place.Type>; readonly refusal: Option.Option<typeof Refusal.Type> } => {
            const isLoose = ({ zone }: Area) => !isFolder(zone) && zones[zone]?.surface === undefined && zones[zone]?.sides === undefined;
            const [underPointer, nearby] = Array.partition(areas, (area) => (area.isUnderPointer ? Result.succeed(area) : Result.fail(area)));
            const ordered = underPointer[0] !== undefined && isLoose(underPointer[0]) ? [...nearby, ...underPointer] : [...underPointer, ...nearby];
            const locations = ordered.map((area) => {
                const place = placeIn(payload, area);
                const reason = refusal(payload, place, operation);
                const row = Option.filter(area.under, (id) => !isCarried(payload)(id));
                const rowPlace = Option.match(row, { onNone: () => place, onSome: (id) => Place.cases.On.make({ id, side: 'center' }) });
                return { place: Option.some(Option.isSome(reason) ? rowPlace : place), refusal: reason };
            });
            return locations.find((location) => Option.isNone(location.refusal)) ?? locations[0] ?? { place: Option.none(), refusal: Option.none() };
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
    of: rulesOf,
    apply,
    position: (lists: (typeof Board.Type)['lists'], { payload, place, operation }: Drop): Option.Option<{ readonly position: number; readonly count: number }> => {
        const ids = Place.guards.Between(place) ? apply(lists, { payload, place, operation }, { key: String, copy: String, bring: String })[place.list] : undefined;
        const before = Place.guards.Between(place) && place.before !== null ? ids?.indexOf(place.before) : ids?.length;
        return Option.map(Option.fromUndefinedOr(ids), ({ length }) => ({ position: (before ?? length) - payload.ids.length + 1, count: length }));
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { DragPlacement };
