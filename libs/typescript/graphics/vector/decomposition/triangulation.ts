import { booleanOpWithPolyTree, ClipType, type PolyPath64, PolyTree64, scalePathD } from 'clipper2-ts';
import earcut, { flatten, refine } from 'earcut';
import { Array, Effect, Graph, Number, Option, Order, Predicate, Schema, Struct, UndefinedOr } from 'effect';
import { PolygonKernel } from '#/kernels/polygon';
import type { Path } from '#/path';
import { Point } from '#/primitives/point';
import type { Region } from '#/region';

// --- [TYPES] ---------------------------------------------------------------------------

type Face = readonly [number, number, number];
type Mesh = Pick<Triangulation, 'vertices' | 'indices' | 'constraints'>;
type Edit = { readonly at: Point; readonly cuts: readonly number[]; readonly faces: readonly number[] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const RUPPERT = Math.asin(Math.SQRT1_2 / 2);
const ORIENT_ERROR = (3 + 8 * globalThis.Number.EPSILON) * (globalThis.Number.EPSILON / 2);
const BY_ANGLE = Order.Struct({ angle: Number.Order });
const BY_DEPTH = Order.Struct({ depth: Number.Order });

// --- [MODELS] --------------------------------------------------------------------------

class Quality extends Schema.Opaque<Quality, { readonly brand: unique symbol }>()(
    Schema.Struct({ minAngle: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: RUPPERT })).pipe(Schema.withDecodingDefaultKey(Effect.succeed(RUPPERT)), Schema.withConstructorDefault(Effect.succeed(RUPPERT))), maxArea: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))) }),
) {}

class Triangulation extends Schema.Class<Triangulation, { readonly brand: unique symbol }>('Triangulation')({ vertices: Schema.Array(Point), indices: Schema.Array(Schema.Int), constraints: Schema.Int.pipe(Schema.Array, Schema.Array), deviation: Schema.Finite }) {
    // --- [SCHEMAS]

    static readonly Quality = Quality;

    // --- [CONSTRUCTORS]

    static readonly of = (region: Region, tolerance: typeof Path.Tolerance.Type): Triangulation => {
        const grid = PolygonKernel.grid([region.path]);
        const tree = new PolyTree64();
        booleanOpWithPolyTree(ClipType.Union, grid.rings(region.path, tolerance).closed, null, tree, PolygonKernel.fillRule[region.fillRule]);
        const shapes = polygons(tree, 1 / grid.scale);
        const [, indices] = Array.mapAccum(shapes, 0, (base, shape) => {
            const { vertices, holes, dimensions } = flatten(shape.map(Array.map(Point.toTuple)));
            return [base + vertices.length / dimensions, earcut(vertices, holes, dimensions).map(Number.sum(base))];
        });
        const rings = shapes.flat();
        const [, constraints] = Array.mapAccum(rings, 0, (start, ring) => [start + ring.length, ring.map((_, at) => start + at)]);
        return seal(legalize(Mesh.conform({ vertices: rings.flat(), indices: indices.flat(), constraints })));
    };

    // --- [OPERATIONS]

    refine(quality: Quality = Quality.make({})): Triangulation {
        return seal(Mesh.refine(this, quality));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const sides = <A>(cycle: readonly A[]): readonly (readonly [A, A])[] => Array.zip(cycle, Array.rotate(cycle, -1));

const faces = (indices: readonly number[]): readonly Face[] => Array.chunksOf(indices, 3).filter(Predicate.isTupleOf(3));

const turns = ([a, b, c]: Face): readonly [Face, Face, Face] => [
    [a, b, c],
    [b, c, a],
    [c, a, b],
];

const topology = ({ vertices, indices, constraints }: Mesh) => {
    const key = (from: number, to: number) => from * vertices.length + to;
    const triangles = faces(indices);
    const directed = new Map(triangles.flatMap((face, index) => turns(face).map(([from, to, apex]) => [key(from, to), { from, to, apex, index }] as const)));
    const boundary = constraints.flatMap(sides);
    const constrained = new Set(boundary.flatMap(([from, to]) => [key(from, to), key(to, from)]));
    return { point: (index: number) => Array.getUnsafe(vertices, index), key, triangles, directed, boundary, constrained };
};

const twice = (a: Point, b: Point, c: Point): number => Point.cross(Point.subtract(b, a), Point.subtract(c, a));

const collinear = (a: Point, b: Point, point: Point): boolean => {
    const left = (a.x - point.x) * (b.y - point.y);
    const right = (a.y - point.y) * (b.x - point.x);
    return Math.abs(left - right) <= ORIENT_ERROR * (Math.abs(left) + Math.abs(right));
};

const encroaches = (from: Point, to: Point, point: Point): boolean => Point.dot(Point.subtract(from, point), Point.subtract(to, point)) < 0;

const children = (node: PolyPath64): readonly PolyPath64[] => globalThis.Array.from({ length: node.count }, (_, index) => node.child(index));

const polygons = (parent: PolyPath64, scale: number): readonly (readonly (readonly Point[])[])[] =>
    children(parent).flatMap((outer) => {
        const holes = children(outer);
        return [[outer, ...holes].flatMap((node) => Array.fromNullishOr(node.poly)).map((ring) => scalePathD(ring, scale).map(({ x, y }) => Point.of(x, y))), ...holes.flatMap((hole) => polygons(hole, scale))];
    });

const Mesh = {
    conform(mesh: Mesh): Mesh {
        const { point, key, triangles, directed, boundary, constrained } = topology(mesh);
        const long = Array.fromIterable(directed.values()).filter(({ from, to }) => !directed.has(key(to, from)) && !constrained.has(key(from, to)));
        const loose = [...long.map(({ from, to }) => [from, to] as const), ...boundary.filter(([from, to]) => !directed.has(key(from, to)) && !directed.has(key(to, from)))];
        const seams = new Map(
            Graph.connectedComponents(Graph.fromSnapshot({ type: 'undirected', nodes: Array.sort(Array.dedupe(loose.flat()), Number.Order).map((index) => ({ index, data: undefined })), edges: loose.map(([source, target], index) => ({ index, source, target, data: undefined })) })).flatMap((members) =>
                members.map((vertex) => [vertex, members] as const),
            ),
        );
        const fans = new Map(
            long.flatMap(({ from, to, apex, index }) => {
                const start = point(from);
                const end = point(to);
                const edge = Point.subtract(end, start);
                const extent = Point.dot(edge, edge);
                const pieces = (seams.get(from) ?? []).map((vertex) => ({ vertex, offset: Point.dot(Point.subtract(point(vertex), start), edge) })).filter(({ vertex, offset }) => offset > 0 && offset < extent && collinear(start, end, point(vertex)));
                return Array.match(pieces, { onEmpty: Array.empty, onNonEmpty: (inner) => [[index, Array.window([from, ...Array.sortWith(inner, Struct.get('offset'), Number.Order).map(Struct.get('vertex')), to], 2).flatMap(([a, b]) => [a, b, apex])] as const] });
            }),
        );
        return fans.size === 0 ? mesh : Mesh.conform({ ...mesh, indices: triangles.flatMap((face, at) => fans.get(at) ?? face) });
    },
    refine(mesh: Mesh, quality: Quality): Mesh {
        const { point, key, triangles, directed, constrained } = topology(mesh);
        const segments = mesh.constraints.flatMap((ring) => {
            const sharp = Array.zipWith(Array.zip(Array.rotate(ring, 1), ring), Array.rotate(ring, -1), ([before, at], after) => Point.dot(Point.subtract(point(before), point(at)), Point.subtract(point(after), point(at))) > 0);
            return Array.zip(sides(ring), sides(sharp)).map(([[from, to], [fromSharp, toSharp]]) => {
                const ends = [point(from), point(to)] as const;
                const inside = directed.get(key(from, to)) ?? directed.get(key(to, from));
                const length = Point.distance(...ends);
                const reach = 2 ** Math.floor(Math.log2((2 * length) / 3)) / length;
                const shifted = fromSharp ? reach : 1 - reach;
                const along = fromSharp === toSharp ? 0.5 : shifted;
                return { ends, apex: UndefinedOr.map(inside, ({ apex }) => point(apex)), at: Point.lerp(...ends, along), cuts: [key(from, to), key(to, from)], faces: Array.fromNullishOr(inside?.index) };
            });
        });
        const boundary = new Map(segments.flatMap((segment) => segment.cuts.map((cut) => [cut, segment] as const)));
        const locate = (index: number, at: Point): Edit | undefined => {
            const face = Array.getUnsafe(triangles, index);
            const area = twice(point(face[0]), point(face[1]), point(face[2]));
            const exit = Array.min(
                Array.map(turns(face), ([u, w]) => ({ u, w, depth: (u < w ? twice(point(u), point(w), at) : -twice(point(w), point(u), at)) / area })),
                BY_DEPTH,
            );
            return exit.depth >= 0
                ? Option.match(
                      Array.findFirst(turns(face), ([u, w]) => collinear(point(u), point(w), at)),
                      { onNone: () => ({ at, cuts: [], faces: [index] }), onSome: ([u, w]) => ({ at, cuts: [key(u, w), key(w, u)], faces: [index, ...Array.fromNullishOr(directed.get(key(w, u))?.index)] }) },
                  )
                : UndefinedOr.match(directed.get(key(exit.w, exit.u)), { onUndefined: () => boundary.get(key(exit.u, exit.w)), onDefined: (next) => locate(next.index, at) });
        };
        const candidates = Array.sort(
            triangles.flatMap((face, index) => {
                const a = point(face[0]);
                const b = point(face[1]);
                const c = point(face[2]);
                const ab = Point.subtract(b, a);
                const ac = Point.subtract(c, a);
                const area = Point.cross(ab, ac);
                const corner = Array.min(
                    Array.map(turns(face), ([at, toward, away]) => ({ angle: Point.angle(Point.subtract(point(toward), point(at)), Point.subtract(point(away), point(at))), exempt: constrained.has(key(at, toward)) && constrained.has(key(at, away)) })),
                    BY_ANGLE,
                );
                return Option.liftPredicate(corner, ({ angle, exempt }) => Math.abs(area) / 2 > (quality.maxArea ?? Infinity) || (angle < quality.minAngle && !exempt)).pipe(
                    Option.map(({ angle }) => {
                        const u = Point.dot(ab, ab);
                        const v = Point.dot(ac, ac);
                        const center = Point.add(a, Point.of((ac.y * u - ab.y * v) / (2 * area), (ab.x * v - ac.x * u) / (2 * area)));
                        return { center, radius: Point.distance(a, center), angle, index };
                    }),
                    Option.toArray,
                );
            }),
            BY_ANGLE,
        );
        return Option.match(
            Array.findFirst(
                [
                    () => segments.filter(({ ends, apex }) => apex !== undefined && encroaches(...ends, apex)),
                    () => segments.filter(({ ends }) => candidates.some(({ center }) => encroaches(...ends, center))),
                    () => Array.dedupeWith(candidates, (a, b) => !(Point.distance(a.center, b.center) >= Math.max(a.radius, b.radius))).flatMap(({ index, center }) => Array.fromNullishOr(locate(index, center))),
                ],
                (stage: () => readonly Edit[]) => Option.liftPredicate(stage(), Array.isReadonlyArrayNonEmpty),
            ),
            {
                onNone: () => mesh,
                onSome: (edits) => {
                    const claims = new Map(Array.reverse(edits.flatMap((edit, rank) => edit.faces.map((face) => [face, rank] as const))));
                    const kept = edits.filter((edit, rank) => edit.faces.every((face) => claims.get(face) === rank)).map((edit, rank) => ({ ...edit, vertex: mesh.vertices.length + rank }));
                    const owner = new Map(kept.flatMap((edit) => edit.faces.map((face) => [face, edit] as const)));
                    const inserted = new Map(kept.flatMap(({ cuts, vertex }) => cuts.map((cut) => [cut, vertex] as const)));
                    return Mesh.refine(
                        legalize({
                            vertices: [...mesh.vertices, ...kept.map(Struct.get('at'))],
                            indices: triangles.flatMap((face, index) =>
                                UndefinedOr.match(owner.get(index), {
                                    onUndefined: () => face,
                                    onDefined: ({ cuts, vertex }) => Array.match(cuts, { onEmpty: () => turns(face).flatMap(([u, w]) => [u, w, vertex]), onNonEmpty: () => turns(face).flatMap(([u, w, apex]) => (inserted.get(key(u, w)) === vertex ? [u, vertex, apex, vertex, w, apex] : [])) }),
                                }),
                            ),
                            constraints: mesh.constraints.map((ring) => sides(ring).flatMap(([a, b]) => [a, ...Array.fromNullishOr(inserted.get(key(a, b)))])),
                        }),
                        quality,
                    );
                },
            },
        );
    },
};

const legalize = (mesh: Mesh): Mesh => {
    const indices = [...mesh.indices];
    refine(indices, mesh.vertices.flatMap(Point.toTuple));
    return { ...mesh, indices };
};

const seal = (mesh: Mesh): Triangulation => {
    const point = (index: number) => Array.getUnsafe(mesh.vertices, index);
    const region = Math.abs(Number.sumAll(mesh.constraints.flatMap(sides).map(([a, b]) => Point.cross(point(a), point(b)))));
    const covered = Number.sumAll(faces(mesh.indices).map(([a, b, c]) => Math.abs(twice(point(a), point(b), point(c)))));
    return Triangulation.make({ ...mesh, deviation: Option.getOrElse(Number.divide(Math.abs(covered - region), region), () => 0) });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Triangulation };
