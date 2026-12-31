import { booleanOpWithPolyTree, ClipType, FillRule, InternalClipper, type PolyPath64, PolyTree64, scalePaths64, scalePathsD } from 'clipper2-ts';
import earcut, { flatten, refine } from 'earcut';
import { Array, Effect, Number, Option, Order, Predicate, Result, Schema, Struct, UndefinedOr } from 'effect';
import { circumCenter } from 'flo-vector2d';
import { VectorError } from '#/errors';
import type { Path } from '#/path';
import { Box } from '#/primitives/box';
import { Point } from '#/primitives/point';
import { SpatialIndex } from '#/queries/spatial-index';
import type { Region } from '#/region';

// --- [VALUES] --------------------------------------------------------------------------

const FILL_RULE = { nonzero: FillRule.NonZero, evenodd: FillRule.EvenOdd } as const satisfies Record<typeof Path.FillRule.Type, FillRule>;
const ORIENT_ERROR = (3 + 8 * globalThis.Number.EPSILON) * (globalThis.Number.EPSILON / 2);
const RUPPERT = Math.asin(Math.SQRT1_2 / 2);

const BY_ANGLE = Order.Struct({ angle: Number.Order });
const BY_DEPTH = Order.Struct({ depth: Number.Order });
const BY_LENGTH = Order.Struct({ length: Number.Order });

// --- [TYPES] ---------------------------------------------------------------------------

type Edit = { readonly position: Point; readonly edges: readonly number[]; readonly faces: readonly number[] };
type Face = readonly [number, number, number];
type Mesh = Pick<Triangulation, 'vertices' | 'indices' | 'constraints'>;

const Quality = Schema.Struct({ minAngle: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: RUPPERT })).pipe(Schema.withDecodingDefaultKey(Effect.succeed(RUPPERT))), maxArea: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))) });

class Triangulation extends Schema.Class<Triangulation, { readonly brand: unique symbol }>('Triangulation')({ vertices: Schema.Array(Point), indices: Schema.Array(Schema.Int), constraints: Schema.Int.pipe(Schema.Array, Schema.Array), deviation: Schema.Finite }) {
    static readonly Quality = Quality;

    static readonly of = (region: Region, tolerance: typeof Path.Tolerance.Type): Triangulation => {
        const scale = region.path.decimalScale(InternalClipper.maxCoordForSafeAreaProduct);
        const tree = new PolyTree64();
        booleanOpWithPolyTree(ClipType.Union, scalePaths64(region.path.flatten(tolerance).toPolygons(), scale), null, tree, FILL_RULE[region.fillRule]);
        const shapes = polygons(tree).map((nodes) =>
            scalePathsD(
                nodes.flatMap(({ poly }) => Array.fromNullishOr(poly)),
                1 / scale,
            ).map((ring) => ring.map(({ x, y }) => Point.of(x, y))),
        );
        const [, indices] = Array.mapAccum(shapes, 0, (base, shape) => {
            const { vertices, holes, dimensions } = flatten(shape.map(Array.map(Point.toTuple)));
            return [base + vertices.length / dimensions, earcut(vertices, holes, dimensions).map(Number.sum(base))];
        });
        const rings = shapes.flat();
        const [, constraints] = Array.mapAccum(rings, 0, (start, ring) => [start + ring.length, ring.map((_, index) => start + index)]);
        return seal(legalize(conform({ vertices: rings.flat(), indices: indices.flat(), constraints })));
    };

    refine(quality: typeof Quality.Encoded = {}): Result.Result<Triangulation, VectorError> {
        return decodeQuality(quality).pipe(
            Result.map((settings) => seal(insert(this, settings))),
            Result.mapError(VectorError.from({ _tag: 'InvalidArgument' }, 'triangulation quality')),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeQuality = Schema.decodeResult(Quality);

// --- [TOPOLOGY]

const faces = (indices: readonly number[]): readonly Face[] => Array.chunksOf(indices, 3).filter(Predicate.isTupleOf(3));
const sides = <A>(cycle: readonly A[]): readonly (readonly [A, A])[] => Array.zip(cycle, Array.rotate(cycle, -1));

const turns = ([a, b, c]: Face): readonly [Face, Face, Face] => [
    [a, b, c],
    [b, c, a],
    [c, a, b],
];

const topology = ({ vertices, indices, constraints }: Mesh) => {
    const key = (from: number, to: number) => from * vertices.length + to;
    const triangles = faces(indices);
    const directed = new Map(triangles.flatMap((face, index) => turns(face).map(([from, to, apex]) => [key(from, to), { from, to, apex, index }] as const)));
    const constrained = new Set(constraints.flatMap(sides).flatMap(([from, to]) => [key(from, to), key(to, from)]));
    return { point: (index: number) => Array.getUnsafe(vertices, index), key, triangles, directed, constrained };
};

// --- [PREDICATES]

const collinear = (a: Point, b: Point, point: Point): boolean => {
    const left = (a.x - point.x) * (b.y - point.y);
    const right = (a.y - point.y) * (b.x - point.x);
    return Math.abs(left - right) <= ORIENT_ERROR * (Math.abs(left) + Math.abs(right));
};

const encroaches = (from: Point, to: Point, point: Point): boolean => Point.dot(Point.subtract(from, point), Point.subtract(to, point)) < 0;
const orient2d = (a: Point, b: Point, c: Point): number => Point.cross(Point.subtract(b, a), Point.subtract(c, a));

// --- [STAGES]

const children = (node: PolyPath64): readonly PolyPath64[] => globalThis.Array.from({ length: node.count }, (_, index) => node.child(index));
const polygons = (parent: PolyPath64): readonly (readonly PolyPath64[])[] => children(parent).flatMap((outer) => [[outer, ...children(outer)], ...children(outer).flatMap(polygons)]);

const conform = (mesh: Mesh): Mesh => {
    const { point, key, triangles, directed, constrained } = topology(mesh);
    const unpairedEdges = directed
        .values()
        .filter(({ from, to }) => !directed.has(key(to, from)) && !constrained.has(key(from, to)))
        .toArray();
    const index = SpatialIndex.of(unpairedEdges.length === 0 ? [] : [...mesh.vertices.keys()], (vertex) => Box.around(point(vertex), 0));
    const fans = new Map(
        unpairedEdges.flatMap(({ from, to, apex, index: face }) => {
            const collinearVertices = index.search(Box.fromPoints([point(from), point(to)]).value, (vertex) => vertex !== from && vertex !== to && collinear(point(from), point(to), point(vertex)));
            const interior = Array.sortWith(collinearVertices, (vertex) => Point.distance(point(from), point(vertex)), Number.Order);
            return collinearVertices.length === 0 ? [] : [[face, Array.window([from, ...interior, to], 2).flatMap(([a, b]) => [a, b, apex])] as const];
        }),
    );
    return fans.size === 0 ? mesh : conform({ ...mesh, indices: triangles.flatMap((face, faceIndex) => fans.get(faceIndex) ?? face) });
};

const legalize = (mesh: Mesh): Mesh => {
    const indices = [...mesh.indices];
    refine(indices, mesh.vertices.flatMap(Point.toTuple));
    return { ...mesh, indices };
};

const insert = (mesh: Mesh, quality: typeof Quality.Type): Mesh => {
    const { point, key, triangles, directed, constrained } = topology(mesh);
    const segments = mesh.constraints.flatMap((ring) => {
        const sharp = Array.zipWith(Array.zip(Array.rotate(ring, 1), ring), Array.rotate(ring, -1), ([before, vertex], after) => Point.dot(Point.subtract(point(before), point(vertex)), Point.subtract(point(after), point(vertex))) > 0);
        return Array.zip(sides(ring), sides(sharp)).map(([[from, to], [fromSharp, toSharp]]) => {
            const ends = [point(from), point(to)] as const;
            const inside = directed.get(key(from, to)) ?? directed.get(key(to, from));
            const length = Point.distance(...ends);
            const reach = 2 ** Math.floor(Math.log2((2 * length) / 3)) / length;
            const offCenter = fromSharp ? reach : 1 - reach;
            const ratio = fromSharp === toSharp ? 0.5 : offCenter;
            return { ends, apex: UndefinedOr.map(inside, ({ apex }) => point(apex)), position: Point.lerp(...ends, ratio), edges: [key(from, to), key(to, from)], faces: Array.fromNullishOr(inside?.index) };
        });
    });
    const boundary = new Map(segments.flatMap((segment) => segment.edges.map((edge) => [edge, segment] as const)));
    const locate = (index: number, position: Point): Edit | undefined => {
        const face = Array.getUnsafe(triangles, index);
        const area = orient2d(point(face[0]), point(face[1]), point(face[2]));
        const exit = Array.min(
            Array.map(turns(face), ([u, w]) => ({ u, w, depth: (u < w ? orient2d(point(u), point(w), position) : -orient2d(point(w), point(u), position)) / area })),
            BY_DEPTH,
        );
        return exit.depth >= 0
            ? Option.match(
                  Array.findFirst(turns(face), ([u, w]) => collinear(point(u), point(w), position)),
                  { onNone: () => ({ position, edges: [], faces: [index] }), onSome: ([u, w]) => ({ position, edges: [key(u, w), key(w, u)], faces: [index, ...Array.fromNullishOr(directed.get(key(w, u))?.index)] }) },
              )
            : UndefinedOr.match(directed.get(key(exit.w, exit.u)), { onUndefined: () => boundary.get(key(exit.u, exit.w)), onDefined: (next) => locate(next.index, position) });
    };
    const poorTriangles = triangles.flatMap((face, index) => {
        const a = point(face[0]);
        const b = point(face[1]);
        const c = point(face[2]);
        const area = Math.abs(orient2d(a, b, c));
        const lengths = Array.map(turns(face), ([u, w, apex]) => ({ length: Point.distance(point(u), point(w)), u, w, apex }));
        const { length, u, w, apex } = Array.min(lengths, BY_LENGTH);
        const spread = Number.multiplyAll(lengths.map(Struct.get('length')));
        const angle = Math.asin(Math.min(1, (area * length) / spread));
        const isCorner = constrained.has(key(apex, u)) && constrained.has(key(apex, w));
        return area / 2 > (quality.maxArea ?? Infinity) || (angle < quality.minAngle && !isCorner) ? [{ index, angle, radius: spread / (2 * area), center: Point.add(a, Point.fromTuple(circumCenter([Point.zero, Point.subtract(b, a), Point.subtract(c, a)].map(Point.toTuple)))) }] : [];
    });
    const candidates = Array.sort(poorTriangles, BY_ANGLE).map((candidate, rank) => ({ ...candidate, rank, reach: Box.around(candidate.center, 2 * candidate.radius) }));
    const centers = SpatialIndex.of(candidates, Struct.get('reach'));
    return Option.match(
        Array.findFirst(
            [
                () => segments.filter(({ ends, apex }) => apex !== undefined && encroaches(...ends, apex)),
                () => segments.filter(({ ends }) => centers.collides(Box.around(Point.lerp(...ends, 0.5), Point.distance(...ends)), ({ center }) => encroaches(...ends, center))),
                () => candidates.filter(({ rank, center, radius, reach }) => !centers.collides(reach, (other) => other.rank < rank && Point.distance(center, other.center) < Math.max(radius, other.radius))).flatMap(({ index, center }) => Array.fromNullishOr(locate(index, center))),
            ],
            (stage: () => readonly Edit[]) => Option.liftPredicate(stage(), Array.isReadonlyArrayNonEmpty),
        ),
        {
            onNone: () => mesh,
            onSome: (edits) => {
                const claims = new Map(Array.reverse(edits.flatMap((edit, rank) => edit.faces.map((face) => [face, rank] as const))));
                const appliedEdits = edits.filter((edit, rank) => edit.faces.every((face) => claims.get(face) === rank)).map((edit, rank) => ({ ...edit, vertex: mesh.vertices.length + rank }));
                const owner = new Map(appliedEdits.flatMap((edit) => edit.faces.map((face) => [face, edit] as const)));
                const edgeVertices = new Map(appliedEdits.flatMap(({ edges, vertex }) => edges.map((edge) => [edge, vertex] as const)));
                return insert(
                    legalize({
                        vertices: [...mesh.vertices, ...appliedEdits.map(Struct.get('position'))],
                        indices: triangles.flatMap((face, index) =>
                            UndefinedOr.match(owner.get(index), {
                                onUndefined: () => face,
                                onDefined: ({ edges, vertex }) => Array.match(edges, { onEmpty: () => turns(face).flatMap(([u, w]) => [u, w, vertex]), onNonEmpty: () => turns(face).flatMap(([u, w, apex]) => (edgeVertices.get(key(u, w)) === vertex ? [u, vertex, apex, vertex, w, apex] : [])) }),
                            }),
                        ),
                        constraints: mesh.constraints.map((ring) => sides(ring).flatMap(([a, b]) => [a, ...Array.fromNullishOr(edgeVertices.get(key(a, b)))])),
                    }),
                    quality,
                );
            },
        },
    );
};

const seal = (mesh: Mesh): Triangulation => {
    const point = (index: number) => Array.getUnsafe(mesh.vertices, index);
    const regionArea = Math.abs(Number.sumAll(mesh.constraints.flatMap(sides).map(([a, b]) => Point.cross(point(a), point(b)))));
    const meshArea = Number.sumAll(faces(mesh.indices).map(([a, b, c]) => Math.abs(orient2d(point(a), point(b), point(c)))));
    return Triangulation.make({ ...mesh, deviation: Option.getOrElse(Number.divide(Math.abs(meshArea - regionArea), regionArea), () => 0) });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Triangulation };
