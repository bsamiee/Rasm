import { Array, Equal, Equivalence, HashSet, Number, Option, Order, Record, Schema, Struct } from 'effect';
import { Boxes } from '#/boxes';

// --- [VALUES] --------------------------------------------------------------------------

const middle = { minimum: 0.25, maximum: 0.75 };

const sides = ['start', 'end', 'top', 'bottom', 'center'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Target = Schema.TaggedUnion({ Between: { container: Schema.String, before: Schema.NullOr(Schema.String) }, Edge: { container: Schema.String, side: Schema.Literals(sides) }, Point: { container: Schema.String, x: Schema.Finite, y: Schema.Finite }, Outside: {} });

const Payload = Schema.Struct({ ids: Schema.NonEmptyArray(Schema.String), kinds: Schema.Array(Schema.String), source: Schema.String });

const Shared = { id: Schema.String, accepts: Schema.String.pipe(Schema.Array, Schema.optionalKey), capacity: Schema.optionalKey(Schema.Natural) };

const Length = Schema.Finite.check(Schema.isGreaterThan(0));

const Zone = Schema.TaggedUnion({ Sequence: { ...Shared, axis: Schema.Literals(['inline', 'block']) }, Outline: { ...Shared, indent: Length }, Edges: { ...Shared, band: Length }, Surface: { ...Shared, grid: Schema.Struct({ x: Length, y: Length }) } });

const Region = Schema.Struct({ zones: Schema.Array(Zone), lists: Schema.Record(Schema.String, Schema.Array(Schema.String)), kinds: Schema.optional(Schema.Record(Schema.String, Schema.String)), selected: Schema.optional(Schema.HashSet(Schema.String)), fixed: Schema.optional(Schema.HashSet(Schema.String)) });

const Rect = Schema.Struct(Struct.Record(['left', 'top', 'right', 'bottom'], Schema.Finite));

interface Point {
    readonly x: number;
    readonly y: number;
}

interface Place {
    readonly id: string;
    readonly rect: typeof Rect.Type;
}

interface Aim {
    readonly point: Point;
    readonly bounds: typeof Rect.Type;
    readonly rtl: boolean;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LISTS]

const ancestry = (lists: typeof Region.Type.lists) => {
    const parents = new Map(Record.toEntries(lists).flatMap(([container, ids]) => ids.map((id) => [id, container] as const)));
    return (id: string): readonly string[] =>
        Array.unfold(
            Option.some(id),
            Option.map((at) => [at, Option.fromUndefinedOr(parents.get(at))] as const),
        );
};

const accepts = ({ accepts: kinds, capacity = Infinity }: typeof Zone.Type, payload: typeof Payload.Type, held: readonly string[]): boolean => (kinds === undefined || payload.kinds.every((kind) => kinds.includes(kind))) && new Set([...held, ...payload.ids]).size <= capacity;

// --- [GEOMETRY]

const share = (value: number, start: number, end: number) => (end > start ? (value - start) / (end - start) : 0);

const sequence = (places: readonly Place[], axis: 'inline' | 'block', { x, y }: Point, rtl: boolean): string | null => {
    const sign = rtl ? -1 : 1;
    const [at, center] = axis === 'block' ? [y, ({ rect }: Place) => (rect.top + rect.bottom) / 2] : [x * sign, ({ rect }: Place) => ((rect.left + rect.right) / 2) * sign];
    const lines = Array.match(places, { onEmpty: () => [], onNonEmpty: Array.groupWith((next, first) => axis === 'block' || Boxes.sameRow(next.rect, first.rect)) });
    const away = (line: Array.NonEmptyReadonlyArray<Place>) => Number.max(0, Number.max(Number.ReducerMin.combineAll(line.map(({ rect }) => rect.top)) - y, y - Number.ReducerMax.combineAll(line.map(({ rect }) => rect.bottom))));
    const nearest = lines.reduce((best, line, index) => (away(line) <= best.distance ? { index, distance: away(line) } : best), { index: 0, distance: Infinity }).index;
    const next = lines[nearest]?.find((place) => at < center(place)) ?? lines[nearest + 1]?.[0];
    return next?.id ?? null;
};

const outline = ({ id: root, indent }: typeof Zone.cases.Outline.Type, places: readonly Place[], { point, bounds, rtl }: Aim, { lists }: typeof Region.Type, { ids }: typeof Payload.Type): typeof Target.Type => {
    const over = places.find(({ id, rect }) => Record.has(lists, id) && Number.between(share(point.y, rect.top, rect.bottom), middle));
    const below = places.findIndex(({ rect }) => point.y < (rect.top + rect.bottom) / 2);
    const at = below === -1 ? places.length : below;
    const previous = places[at - 1]?.id;
    const next = places[at]?.id;
    const above = ancestry(lists);
    const upper = previous === undefined ? [root] : above(previous);
    const lower = next === undefined ? [root] : above(next);
    const opened = lower[1] === previous || (previous !== undefined && lists[previous]?.every((child) => ids.includes(child)) === true);
    const limits = { minimum: Number.max(0, lower.length - 2), maximum: Number.max(0, upper.length - (opened ? 1 : 2)) };
    const depth = Number.clamp(Math.round((rtl ? bounds.right - point.x : point.x - bounds.left) / indent), limits);
    const between = { container: upper.at(-depth - 1) ?? root, before: lower.length - 2 === depth ? (next ?? null) : null };
    return Target.cases.Between.make(over === undefined ? between : { container: over.id, before: null });
};

const edge = (band: number, { point, bounds, rtl }: Aim): (typeof sides)[number] => {
    const x = share(point.x, bounds.left, bounds.right);
    const y = share(point.y, bounds.top, bounds.bottom);
    const near = { start: rtl ? 1 - x : x, end: rtl ? x : 1 - x, top: y, bottom: 1 - y, center: band };
    return Array.min(
        sides,
        Order.mapInput(Number.Order, (side) => near[side]),
    );
};

const snap = (value: number, step: number) => Math.round(value / step) * step;

const stops = (region: typeof Region.Type, payload: typeof Payload.Type): readonly (readonly (typeof Target.Type)[])[] => {
    const { zones, lists } = region;
    const above = ancestry(lists);
    const takes = (zone: typeof Zone.Type, container: string) => accepts(zone, payload, lists[container] ?? []);
    const between = Record.toEntries(lists).flatMap(([container, ids]) => {
        const line = above(container);
        const open = !line.some((id) => payload.ids.includes(id)) && zones.some((zone) => zone.id === line.at(-1) && (Zone.guards.Sequence(zone) || Zone.guards.Outline(zone)) && takes(zone, container));
        return open ? [[...ids.filter((id) => !payload.ids.includes(id)), null].map((before) => Target.cases.Between.make({ container, before }))] : [];
    });
    const edges = zones.flatMap((zone) => (Zone.guards.Edges(zone) && takes(zone, zone.id) ? [sides.map((side) => Target.cases.Edge.make({ container: zone.id, side }))] : []));
    return [...between, ...edges];
};

const Placement = Object.assign(Schema.Struct({ payload: Payload, target: Target, effect: Schema.Literals(['move', 'copy']) }), {
    Target,
    Payload,
    Zone,
    Region,
    Rect,
    payload: ({ lists, kinds = {}, selected = HashSet.empty(), fixed = HashSet.empty() }: typeof Region.Type, id: string): Option.Option<typeof Payload.Type> => {
        const wanted = HashSet.has(selected, id) ? selected : HashSet.make(id);
        const moves = (other: string) => HashSet.has(wanted, other) && !HashSet.has(fixed, other);
        const above = ancestry(lists);
        const ids = Record.values(lists)
            .flat()
            .filter((other) => moves(other) && !above(other).slice(1).some(moves));
        return Option.gen(function* () {
            const source = yield* Option.fromUndefinedOr(above(id)[1]);
            const moving = yield* Option.liftPredicate(ids, Array.isArrayNonEmpty);
            yield* Option.liftPredicate(id, moves);
            return Payload.make({ ids: moving, kinds: Array.dedupe(moving.map((other) => kinds[other] ?? '')), source });
        });
    },
    origin: ({ lists }: typeof Region.Type, { ids, source }: typeof Payload.Type, id: string): typeof Target.Type => {
        const siblings = lists[source] ?? [];
        return Target.cases.Between.make({ container: source, before: siblings.slice(siblings.indexOf(id) + 1).find((next) => !ids.includes(next)) ?? null });
    },
    locate: (region: typeof Region.Type, payload: typeof Payload.Type, zone: typeof Zone.Type, places: readonly Place[], aim: Aim): Option.Option<typeof Target.Type> => {
        const { point, bounds, rtl } = aim;
        const above = ancestry(region.lists);
        const rest = places.filter(({ id }) => !above(id).some((held) => payload.ids.includes(held)));
        const locate = Zone.match({
            Sequence: ({ id, axis }) => Target.cases.Between.make({ container: id, before: sequence(rest, axis, point, rtl) }),
            Outline: (held) => outline(held, rest, aim, region, payload),
            Edges: ({ id, band }) => Target.cases.Edge.make({ container: id, side: edge(band, aim) }),
            Surface: ({ id, grid }) => Target.cases.Point.make({ container: id, x: snap(point.x - bounds.left, grid.x), y: snap(point.y - bounds.top, grid.y) }),
        });
        const held = places.map(({ id }) => id);
        return Option.map(
            Option.liftPredicate(zone, (found) => accepts(found, payload, held)),
            locate,
        );
    },
    stops,
    step: (region: typeof Region.Type, { payload, target }: { readonly payload: typeof Payload.Type; readonly target: typeof Target.Type }, { along, across }: { readonly along: number; readonly across: number }): typeof Target.Type => {
        const lines = stops(region, payload);
        const line = lines.findIndex((held) => held.some(Equal.equals(target)));
        const place = lines[line]?.findIndex(Equal.equals(target)) ?? 0;
        const near = <A>(items: readonly A[], index: number) => items[Number.clamp(index, { minimum: 0, maximum: Number.max(0, items.length - 1) })];
        return (line === -1 ? lines[0]?.[0] : near(near(lines, line + across) ?? [], place + along)) ?? target;
    },
    place: <A>(
        lists: Record.ReadonlyRecord<string, readonly A[]>,
        { payload, target, effect }: { readonly payload: typeof Payload.Type; readonly target: typeof Target.Type; readonly effect: 'move' | 'copy' },
        { key, copy }: { readonly key: (item: A) => string; readonly copy: (item: A) => A },
    ): Record.ReadonlyRecord<string, readonly A[]> =>
        Target.matchOrElse(
            target,
            {
                Between: ({ container, before }) => {
                    const moves = (item: A) => payload.ids.includes(key(item));
                    const moving = Record.values(lists).flat().filter(moves);
                    const rest = effect === 'copy' ? lists : Record.map(lists, (items) => items.filter((item) => !moves(item)));
                    const kept = rest[container] ?? [];
                    const at = kept.findIndex((item) => key(item) === before);
                    return { ...rest, [container]: kept.toSpliced(at === -1 ? kept.length : at, 0, ...(effect === 'copy' ? moving.map(copy) : moving)) };
                },
            },
            () => lists,
        ),
    changes: (lists: typeof Region.Type.lists, placement: { readonly payload: typeof Payload.Type; readonly target: typeof Target.Type; readonly effect: 'move' | 'copy' }): boolean =>
        Target.matchOrElse(placement.target, { Between: () => !Record.makeEquivalence(Array.makeEquivalence(Equivalence.String))(lists, Placement.place(lists, placement, { key: String, copy: String })), Outside: () => false }, () => true),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Placement };
