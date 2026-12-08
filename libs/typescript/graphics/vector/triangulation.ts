import { booleanOpWithPolyTree, ClipType, type PolyPath64, PolyTree64, scalePathD } from 'clipper2-ts';
import earcut, { flatten, refine } from 'earcut';
import { Array, Effect, Graph, Match, Number, Option, Order, pipe, Predicate, Schema, Struct } from 'effect';
import { PolygonKernel } from '#/kernels/polygon';
import type { Path } from '#/path';
import { Point } from '#/point';
import type { Region } from '#/region';

// --- [TYPES] ---------------------------------------------------------------------------

type Face = readonly [number, number, number];
type Mesh = Pick<Triangulation, 'vertices' | 'indices' | 'constraints'>;
type Edit = { readonly at: Point; readonly edge: Option.Option<readonly [number, number]>; readonly faces: readonly number[] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const RUPPERT = Math.asin(Math.SQRT1_2 / 2);
const ORIENT_ERROR = (3 + 8 * globalThis.Number.EPSILON) * (globalThis.Number.EPSILON / 2);
const BY_ANGLE = Order.mapInput(Number.Order, ({ angle }: { readonly angle: number }) => angle);
const BY_DEPTH = Order.mapInput(Number.Order, ({ depth }: { readonly depth: number }) => depth);

// --- [MODELS] --------------------------------------------------------------------------

class Quality extends Schema.Opaque<Quality, { readonly brand: unique symbol }>()(
    Schema.Struct({
        minAngle: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: RUPPERT })).pipe(Schema.withDecodingDefaultKey(Effect.succeed(RUPPERT)), Schema.withConstructorDefault(Effect.succeed(RUPPERT))),
        maxArea: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))),
    }),
) {}

class Triangulation extends Schema.Class<Triangulation, { readonly brand: unique symbol }>('Triangulation')({
    vertices: Schema.Array(Point),
    indices: Schema.Array(Schema.Int),
    constraints: Schema.Int.pipe(Schema.Array, Schema.Array),
    deviation: Schema.Finite,
}) {
    // --- [SCHEMAS]

    static readonly Quality = Quality;

    // --- [CONSTRUCTORS]

    static readonly of = (region: Region, tolerance: typeof Path.Tolerance.Type): Triangulation => {
        const grid = PolygonKernel.grid([region.path]);
        const tree = new PolyTree64();
        booleanOpWithPolyTree(ClipType.Union, grid.rings(region.path, tolerance).closed, null, tree, PolygonKernel.fillRule[region.fillRule]);
        const [, meshes] = Array.mapAccum(polygons(tree, 1 / grid.scale), 0, (base, rings) => {
            const vertices = rings.flat();
            const { vertices: coordinates, holes } = flatten(rings.map(Array.map(Point.toTuple)));
            const [, constraints] = Array.mapAccum(rings, 0, (start, ring) => [start + ring.length, ring.map((_, at) => start + at)]);
            const { indices } = legalize({ vertices, indices: conform(earcut(coordinates, holes), vertices, constraints), constraints });
            return [base + vertices.length, { vertices, indices: indices.map(Number.sum(base)), constraints: constraints.map(Array.map(Number.sum(base))) }];
        });
        return seal({ vertices: meshes.flatMap(Struct.get('vertices')), indices: meshes.flatMap(Struct.get('indices')), constraints: meshes.flatMap(Struct.get('constraints')) });
    };

    // --- [OPERATIONS]

    refined(quality: Quality = Quality.make({})): Triangulation {
        return seal(ruppert(this, quality));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const rotate = <A>(cycle: readonly A[], by: number): readonly A[] => [...Array.drop(cycle, by), ...Array.take(cycle, by)];

const sides = <A>(cycle: readonly A[]): readonly (readonly [A, A])[] => Array.zip(cycle, rotate(cycle, 1));

const faces = (indices: readonly number[]): readonly Face[] => globalThis.Array.from({ length: indices.length / 3 }, (_, face) => indices.slice(3 * face, 3 * face + 3)).filter(Predicate.isTupleOf(3));

const turns = ([a, b, c]: Face): readonly [Face, Face, Face] => [
    [a, b, c],
    [b, c, a],
    [c, a, b],
];

const keyed = (size: number) => (from: number, to: number) => from * size + to;

const twice = (a: Point, b: Point, c: Point): number => Point.cross(Point.subtract(b, a), Point.subtract(c, a));

const collinear = (a: Point, b: Point, point: Point): boolean => {
    const [left, right] = [(a.x - point.x) * (b.y - point.y), (a.y - point.y) * (b.x - point.x)];
    return Math.abs(left - right) <= ORIENT_ERROR * (Math.abs(left) + Math.abs(right));
};

const encroaches = (from: Point, to: Point, point: Point): boolean => Point.dot(Point.subtract(from, point), Point.subtract(to, point)) < 0;

const children = (node: PolyPath64): readonly PolyPath64[] => globalThis.Array.from({ length: node.count }, (_, index) => node.child(index));

const polygons = (parent: PolyPath64, scale: number): readonly (readonly (readonly Point[])[])[] =>
    children(parent).flatMap((outer) => {
        const holes = children(outer);
        return [[outer, ...holes].flatMap((node) => Array.fromNullishOr(node.poly)).map((ring) => scalePathD(ring, scale).map(({ x, y }) => Point.of(x, y))), ...holes.flatMap((hole) => polygons(hole, scale))];
    });

const conform = (indices: readonly number[], vertices: readonly Point[], constraints: Mesh['constraints']): readonly number[] => {
    const point = (index: number) => Array.getUnsafe(vertices, index);
    const key = keyed(vertices.length);
    const triangles = faces(indices);
    const edges = new Map(triangles.flatMap((face, at) => turns(face).map(([from, to, apex]) => [key(from, to), { from, to, apex, at }] as const)));
    const constrained = new Set(constraints.flatMap(sides).flatMap(([from, to]) => [key(from, to), key(to, from)]));
    const long = Array.fromIterable(edges.values()).filter(({ from, to }) => !edges.has(key(to, from)) && !constrained.has(key(from, to)));
    const loose = [...long.map(({ from, to }) => [from, to] as const), ...constraints.flatMap(sides).filter(([from, to]) => !edges.has(key(from, to)) && !edges.has(key(to, from)))];
    const fans = new Map(
        Graph.connectedComponents(
            Graph.fromSnapshot({
                type: 'undirected',
                nodes: Array.sort(Array.dedupe(loose.flat()), Number.Order).map((index) => ({ index, data: undefined })),
                edges: loose.map(([source, target], index) => ({ index, source, target, data: undefined })),
            }),
        ).flatMap((members) => {
            const seam = new Set(members);
            return long
                .filter(({ from }) => seam.has(from))
                .flatMap(({ from, to, apex, at }) => {
                    const [start, end] = [point(from), point(to)];
                    const along = (vertex: number) => Point.dot(Point.subtract(point(vertex), start), Point.subtract(end, start));
                    const pieces = members.filter((vertex) => along(vertex) > 0 && along(vertex) < along(to) && collinear(start, end, point(vertex)));
                    return pieces.length === 0 ? [] : [[at, Array.window([from, ...Array.sort(pieces, Order.mapInput(Number.Order, along)), to], 2).map(([a, b]): Face => [a, b, apex])] as const];
                });
        }),
    );
    return fans.size === 0 ? indices : conform(triangles.flatMap((face, at) => fans.get(at) ?? [face]).flat(), vertices, constraints);
};

const legalize = (mesh: Mesh): Mesh => {
    const indices = [...mesh.indices];
    refine(indices, mesh.vertices.flatMap(Point.toTuple));
    return { ...mesh, indices };
};

const ruppert = (mesh: Mesh, quality: Quality): Mesh => {
    const point = (index: number) => Array.getUnsafe(mesh.vertices, index);
    const key = keyed(mesh.vertices.length);
    const triangles = faces(mesh.indices);
    const across = new Map(triangles.flatMap((face, index) => turns(face).map(([u, w, apex]) => [key(u, w), { index, apex: point(apex) }] as const)));
    const constrained = new Set(mesh.constraints.flatMap(sides).flatMap(([from, to]) => [key(from, to), key(to, from)]));
    const segments = mesh.constraints.flatMap((ring) => {
        const sharp = Array.zipWith(Array.zip(rotate(ring, ring.length - 1), ring), rotate(ring, 1), ([before, at], after) => Point.dot(Point.subtract(point(before), point(at)), Point.subtract(point(after), point(at))) > 0);
        return Array.zip(sides(ring), sides(sharp)).map(([[from, to], [fromSharp, toSharp]]) => {
            const inside = Option.fromUndefinedOr(across.get(key(from, to)) ?? across.get(key(to, from)));
            const length = Point.distance(point(from), point(to));
            const reach = 2 ** Math.floor(Math.log2((2 * length) / 3)) / length;
            const along = Match.value({ from: fromSharp, to: toSharp }).pipe(
                Match.when({ from: true, to: false }, () => reach),
                Match.when({ from: false, to: true }, () => 1 - reach),
                Match.orElse(() => 0.5),
            );
            return {
                ends: [point(from), point(to)] as const,
                apex: Option.map(inside, Struct.get('apex')),
                edit: { at: Point.lerp(point(from), point(to), along), edge: Option.some([from, to] as const), faces: inside.pipe(Option.map(Struct.get('index')), Option.toArray) } satisfies Edit,
            };
        });
    });
    const boundary = new Map(segments.flatMap(({ edit }) => Option.toArray(edit.edge).flatMap(([u, w]) => [[key(u, w), edit] as const, [key(w, u), edit] as const])));
    const locate = (index: number, at: Point): Option.Option<Edit> => {
        const face = Array.getUnsafe(triangles, index);
        const exit = Array.min(
            Array.map(turns(face), ([u, w]) => ({ u, w, depth: (u < w ? twice(point(u), point(w), at) : -twice(point(w), point(u), at)) / twice(point(face[0]), point(face[1]), point(face[2])) })),
            BY_DEPTH,
        );
        return exit.depth >= 0
            ? Option.some(
                  Array.findFirst(turns(face), ([u, w]) => collinear(point(u), point(w), at)).pipe(
                      Option.match({
                          onNone: (): Edit => ({ at, edge: Option.none(), faces: [index] }),
                          onSome: ([u, w]): Edit => ({ at, edge: Option.some([u, w] as const), faces: [index, ...Option.fromUndefinedOr(across.get(key(w, u))).pipe(Option.map(Struct.get('index')), Option.toArray)] }),
                      }),
                  ),
              )
            : Option.match(Option.fromUndefinedOr(across.get(key(exit.w, exit.u))), {
                  onNone: () => Option.fromUndefinedOr(boundary.get(key(exit.u, exit.w))),
                  onSome: (next) => locate(next.index, at),
              });
    };
    const candidates = Array.sort(
        triangles.flatMap((face, index) => {
            const [a, b, c] = [point(face[0]), point(face[1]), point(face[2])];
            const [ab, ac, area] = [Point.subtract(b, a), Point.subtract(c, a), twice(a, b, c)];
            const center = Point.add(a, Point.of((ac.y * Point.dot(ab, ab) - ab.y * Point.dot(ac, ac)) / (2 * area), (ab.x * Point.dot(ac, ac) - ac.x * Point.dot(ab, ab)) / (2 * area)));
            const corner = Array.min(
                Array.map(turns(face), ([at, toward, away]) => {
                    const [u, w] = [Point.subtract(point(toward), point(at)), Point.subtract(point(away), point(at))];
                    return { angle: Math.atan2(Math.abs(Point.cross(u, w)), Point.dot(u, w)), exempt: constrained.has(key(at, toward)) && constrained.has(key(at, away)) };
                }),
                BY_ANGLE,
            );
            return Math.abs(area) / 2 > (quality.maxArea ?? Infinity) || (corner.angle < quality.minAngle && !corner.exempt) ? [{ center, radius: Point.distance(a, center), angle: corner.angle, index }] : [];
        }),
        BY_ANGLE,
    );
    return pipe(
        Option.liftPredicate(segments.filter(({ ends: [from, to], apex }) => Option.exists(apex, (opposite) => encroaches(from, to, opposite))).map(Struct.get('edit')), Array.isReadonlyArrayNonEmpty),
        Option.orElse(() => Option.liftPredicate(segments.filter(({ ends: [from, to] }) => candidates.some(({ center }) => encroaches(from, to, center))).map(Struct.get('edit')), Array.isReadonlyArrayNonEmpty)),
        Option.orElse(() =>
            Option.liftPredicate(
                Array.reduce(candidates, Array.empty<(typeof candidates)[number]>(), (kept, candidate) => (kept.every((other) => Point.distance(other.center, candidate.center) >= Math.max(other.radius, candidate.radius)) ? Array.append(kept, candidate) : kept)).flatMap(({ index, center }) =>
                    Option.toArray(locate(index, center)),
                ),
                Array.isReadonlyArrayNonEmpty,
            ),
        ),
        Option.match({
            onNone: () => mesh,
            onSome: (edits) => {
                const claims = new Map(Array.reverse(edits.flatMap((edit, rank) => edit.faces.map((face) => [face, rank] as const))));
                const kept = edits.filter((edit, rank) => edit.faces.every((face) => claims.get(face) === rank)).map((edit, rank) => ({ ...edit, vertex: mesh.vertices.length + rank }));
                const owner = new Map(kept.flatMap((edit) => edit.faces.map((face) => [face, edit] as const)));
                const inserted = new Map(kept.flatMap(({ edge, vertex }) => Option.toArray(edge).flatMap(([u, w]) => [[key(u, w), vertex] as const, [key(w, u), vertex] as const])));
                return ruppert(
                    legalize({
                        vertices: [...mesh.vertices, ...kept.map(Struct.get('at'))],
                        indices: triangles
                            .flatMap((face, index) =>
                                Option.fromUndefinedOr(owner.get(index)).pipe(
                                    Option.match({
                                        onNone: () => [face],
                                        onSome: ({ edge, vertex }): readonly Face[] =>
                                            Option.isNone(edge)
                                                ? turns(face).map(([u, w]): Face => [u, w, vertex])
                                                : turns(face).flatMap(([u, w, apex]): readonly Face[] =>
                                                      inserted.get(key(u, w)) === vertex
                                                          ? [
                                                                [u, vertex, apex],
                                                                [vertex, w, apex],
                                                            ]
                                                          : [],
                                                  ),
                                    }),
                                ),
                            )
                            .flat(),
                        constraints: mesh.constraints.map((ring) => sides(ring).flatMap(([a, b]) => [a, ...Option.toArray(Option.fromUndefinedOr(inserted.get(key(a, b))))])),
                    }),
                    quality,
                );
            },
        }),
    );
};

const seal = (mesh: Mesh): Triangulation => {
    const point = (index: number) => Array.getUnsafe(mesh.vertices, index);
    const region = Math.abs(Number.sumAll(mesh.constraints.flatMap(sides).map(([a, b]) => Point.cross(point(a), point(b)))));
    const covered = Number.sumAll(faces(mesh.indices).map(([a, b, c]) => Math.abs(twice(point(a), point(b), point(c)))));
    return Triangulation.make({ vertices: mesh.vertices, indices: mesh.indices, constraints: mesh.constraints, deviation: Option.getOrElse(Number.divide(Math.abs(covered - region), region), () => 0) });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Triangulation };
