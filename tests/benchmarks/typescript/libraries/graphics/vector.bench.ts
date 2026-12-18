import { Workload } from '@rasm/bench/workload';
import { MedialAxis } from '@rasm/vector/decomposition/medial-axis';
import { Triangulation } from '@rasm/vector/decomposition/triangulation';
import { Stroke } from '@rasm/vector/painting/stroke';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Transform } from '@rasm/vector/primitives/transform';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { SpatialIndex } from '@rasm/vector/queries/spatial-index';
import { Region } from '@rasm/vector/region';
import { Array, identity, Number, Option, Predicate, Result, Schema } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TOLERANCE = Schema.decodeSync(Path.Tolerance)(0.05);
const TRANSFORM = Schema.decodeSync(Transform.Svg)('translate(12,-8) rotate(20) scale(1.25,.85)');
const RADIUS = 10;

// --- [OPERATIONS] ----------------------------------------------------------------------

const segmentCount = (path: Path) => Number.sumAll(path.contours.map(({ segments }) => segments.length));

const plan = (rooms: number) =>
    Array.makeBy(rooms, (index) => {
        const x = (index % 25) * 28;
        const y = Math.floor(index / 25) * 22;
        return `M ${x} ${y} h 18 q 6 0 6 6 v 8 c 0 4 -2 4 -6 4 h -18 q -2 0 -2 -4 v -10 q 0 -4 2 -4 z M ${x + 6} ${y} v 7 q 7 0 7 -7`;
    }).join(' ');

const rect = (x: number, y: number, size: { readonly width: number; readonly height: number }) => Path.fromShape({ _tag: 'Rect', x, y, ...size });

const diskField = (count: number) => Array.makeBy(count, (index) => Region.of(Path.fromShape({ _tag: 'Circle', cx: (index % 5) * 15 + (Math.floor(index / 5) % 20) * 100, cy: Math.floor(index / 100) * 50, r: RADIUS })));

const bounds = (path: Path) => Option.getOrThrow(path.bounds());
const boxValues = ({ x, y, width, height }: Box) => [x, y, width, height];
const close = (actual: number, expected: number, tolerance = 1e-5) => Math.abs(actual - expected) <= tolerance;

const pathShape = (path: Path) => ({
    structure: path.contours.map(({ closed, segments }) => ({ closed, tags: segments.map(({ _tag }) => _tag) })),
    points: path.contours.flatMap(({ start, segments }) => [start, ...segments.flatMap(Path.Segment.match({ Line: ({ to }) => [to], Quad: ({ control, to }) => [control, to], Cubic: ({ control1, control2, to }) => [control1, control2, to] }))]),
});

const lensArea = (a: number, b: number, distance: number) => a ** 2 * Math.acos((distance ** 2 + a ** 2 - b ** 2) / (2 * distance * a)) + b ** 2 * Math.acos((distance ** 2 + b ** 2 - a ** 2) / (2 * distance * b)) - Math.sqrt((-distance + a + b) * (distance + a - b) * (distance - a + b) * (distance + a + b)) / 2;

const chordPrimitive = (radius: number, x: number) => x * Math.sqrt(radius ** 2 - x ** 2) + radius ** 2 * Math.asin(x / radius);

const linearithmic = (size: number) => size * Math.log2(size);

const normalized = (hits: readonly (readonly number[])[]) => hits.map((ids) => ids.toSorted(Number.Order));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/vector', () => {
    it.for([
        { shape: 'plan rooms', sizes: [50, 500], outline: (rooms: number) => Schema.decodeSync(Path.Svg)(plan(rooms)), extent: (rooms: number) => [-2, 0, 698, (rooms / 25 - 1) * 22 + 18] },
        { shape: 'polygon edges', sizes: [400, 4000], outline: (edges: number) => Path.fromPolygons([Array.makeBy(edges, (index) => Point.polar((2 * Math.PI * index) / edges, 100))]), extent: () => [-100, -100, 200, 200] },
    ])('path curve walk and flattening over $shape', async ({ shape, sizes, outline, extent }, { bench }) => {
        await Workload.measure(
            bench,
            sizes.map((size) => [size, { path: outline(size), box: extent(size) }] as const),
            (workload) => [
                workload(`path.bounds ${shape}`, { work: ({ path }) => bounds(path), verify: (output, { box }) => assert.isTrue(Array.zipWith(boxValues(output), box, (value, expected) => close(value, expected)).every(Boolean)), digest: boxValues, cost: identity }),
                workload(`path.transform ${shape}`, {
                    work: ({ path }) => path.transform(TRANSFORM),
                    verify: (output, { path }) => {
                        const source = pathShape(path);
                        const transformed = pathShape(output);
                        assert.deepStrictEqual(transformed.structure, source.structure);
                        assert.strictEqual(transformed.points.length, source.points.length);
                        assert.isTrue(Array.zipWith(source.points, transformed.points, (point, actual) => close(actual.x, TRANSFORM.a * point.x + TRANSFORM.c * point.y + TRANSFORM.e) && close(actual.y, TRANSFORM.b * point.x + TRANSFORM.d * point.y + TRANSFORM.f)).every(Boolean));
                        assert.closeTo(output.signedArea(), path.signedArea() * (TRANSFORM.a * TRANSFORM.d - TRANSFORM.b * TRANSFORM.c), 1e-5);
                    },
                    digest: pathShape,
                    cost: identity,
                }),
                workload(`path.flatten ${shape}`, {
                    work: ({ path }) => path.flatten(TOLERANCE),
                    verify: (output, { path }) => {
                        const { length } = PathMeasure.of(path);
                        assert.strictEqual(output.contours.length, path.contours.length);
                        assert.isTrue(
                            Array.zipWith(
                                path.contours,
                                output.contours,
                                (source, flat) => source.closed === flat.closed && Point.distance(source.start, flat.start) < 1e-8 && Point.distance(source.segments.at(-1)?.to ?? source.start, flat.segments.at(-1)?.to ?? flat.start) < 1e-8 && flat.segments.every(({ _tag }) => _tag === 'Line'),
                            ).every(Boolean),
                        );
                        assert.isAtLeast(segmentCount(output), segmentCount(path));
                        assert.closeTo(
                            Number.sumAll(
                                output.contours.map(({ start, closed, segments }) => {
                                    const points = [start, ...segments.map(({ to }) => to)];
                                    return Number.sumAll(Array.window(closed ? [...points, start] : points, 2).map(([a, b]) => Math.hypot(a.x - b.x, a.y - b.y)));
                                }),
                            ),
                            length,
                            length * 0.01,
                        );
                    },
                    digest: pathShape,
                    cost: identity,
                }),
            ],
        );
    });

    it('SVG parse and analytic path measure', async ({ bench }) => {
        const unit = PathMeasure.of(Schema.decodeSync(Path.Svg)(plan(1))).length;
        await Workload.measure(
            bench,
            [50, 500].map((rooms) => [rooms, { rooms, source: plan(rooms) }] as const),
            (workload) => [workload('path.svg-parse+measure rooms', { work: ({ source }) => PathMeasure.of(Schema.decodeSync(Path.Svg)(source)).length, verify: (length, { rooms }) => assert.closeTo(length, unit * rooms, 1e-5), cost: identity })],
        );
    });

    it('curve-preserving boolean sweep', async ({ bench }) => {
        const clusterArea = 5 * Math.PI * RADIUS ** 2 - 4 * lensArea(RADIUS, RADIUS, 15);
        const chord = (from: number, to: number) => chordPrimitive(RADIUS, to) - chordPrimitive(RADIUS, from);
        const cutArea = clusterArea - chord(-10, -8) - 4 * chord(5, 7);
        await Workload.measure(
            bench,
            [50, 1000].map((count) => {
                const disks = diskField(count);
                const cutters = disks.map(({ path }) => {
                    const { x, y } = bounds(path);
                    return rect(x, y - 2, { width: 2, height: 24 });
                });
                return [count, { clusters: count / 5, disks, union: Region.unionAll(disks), cutters: Region.of(Path.concat(...cutters)) }] as const;
            }),
            (workload) => [
                workload('Region.unionAll disks', { work: ({ disks }) => Math.abs(Region.unionAll(disks).path.signedArea()), verify: (area, { clusters }) => assert.closeTo(area, clusterArea * clusters, 1e-5 * clusterArea * clusters), cost: linearithmic }),
                workload('region.combine disks', { work: ({ union, cutters }) => Math.abs(union.combine(cutters, 'difference').path.signedArea()), verify: (area, { clusters }) => assert.closeTo(area, cutArea * clusters, 1e-5 * clusterArea * clusters), cost: linearithmic }),
            ],
        );
    });

    it('curve-preserving stroke offset', { timeout: 900_000 }, async ({ bench }) => {
        const stroke = Stroke.make({ width: 2.5, cap: 'round', join: Path.Join.cases.Round.make({}) });
        const outer = RADIUS + stroke.width / 2;
        const inner = RADIUS - stroke.width / 2;
        const reference = 5 * Math.PI * (outer ** 2 - inner ** 2) - 4 * (lensArea(outer, outer, 15) - 2 * lensArea(outer, inner, 15) + lensArea(inner, inner, 15));
        await Workload.measure(
            bench,
            [50, 1000].map((count) => [count, { area: (reference * count) / 5, contours: diskField(count).flatMap(({ path }) => path.contours) }] as const),
            (workload) => [workload('stroke.outline contours', { work: ({ contours }) => Math.abs(stroke.outline(Path.make({ contours })).path.signedArea()), verify: (output, { area }) => assert.closeTo(output, area, 1e-5 * area), cost: linearithmic })],
        );
    });

    it('fill rules, Minkowski sums, and triangulation', async ({ bench }) => {
        const sweep = Region.of(rect(0, 0, { width: 2, height: 2 }));
        await Workload.measure(
            bench,
            [5, 50].map((holes) => {
                const size = { width: 10 * 20 + 20, height: Math.ceil(holes / 10) * 20 + 20 };
                const path = Path.concat(rect(0, 0, size), ...Array.makeBy(holes, (index) => rect((index % 10) * 20 + 10, Math.floor(index / 10) * 20 + 10, { width: 10, height: 10 })));
                return [holes, { holes, path, region: Region.of(path, 'evenodd'), area: size.width * size.height - holes * 100, swept: (size.width + 2) * (size.height + 2) - holes * (10 - 2) ** 2 }] as const;
            }),
            (workload) => [
                workload('region.resolve holes', { work: ({ path }) => Region.of(path, 'evenodd').resolve().path.signedArea(), verify: (output, { area }) => assert.closeTo(Math.abs(output), area, 1e-5), cost: (holes) => linearithmic(4 + 4 * holes) }),
                workload('region.minkowski holes', { work: ({ region }) => region.minkowski(sweep, { tolerance: TOLERANCE }).area(), verify: (output, { swept }) => assert.closeTo(output, swept, 1e-5), cost: (holes) => linearithmic(4 + 4 * holes) }),
                workload('Triangulation.of holes', {
                    work: ({ region }) => Triangulation.of(region, TOLERANCE),
                    verify: ({ vertices, indices, deviation }, { holes, area }) => {
                        assert.deepStrictEqual([vertices.length, indices.length], [4 + 4 * holes, 3 * (2 + 6 * holes)]);
                        assert.isBelow(deviation, 1e-5);
                        assert.isTrue(indices.every((index) => index >= 0 && index < vertices.length));
                        assert.closeTo(
                            Number.sumAll(
                                Array.chunksOf(indices, 3)
                                    .filter(Predicate.isTupleOf(3))
                                    .map(([i, j, k]) => {
                                        const a = Array.getUnsafe(vertices, i);
                                        const b = Array.getUnsafe(vertices, j);
                                        const c = Array.getUnsafe(vertices, k);
                                        return Math.abs((b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)) / 2;
                                    }),
                            ),
                            area,
                            1e-5,
                        );
                    },
                    digest: ({ vertices, indices }) => [vertices, indices],
                    cost: (holes) => linearithmic(4 + 4 * holes),
                }),
            ],
        );
    });

    it('medial axis of floorplan bays', async ({ bench }) => {
        await Workload.measure(
            bench,
            [2, 20].map((bays) => [bays, { bays, region: Region.of(Path.concat(...Array.makeBy(bays, (index) => rect(index * 100, 0, { width: 80, height: 20 })))) }] as const),
            (workload) => [
                workload('MedialAxis.of bays', {
                    work: ({ region }) => Result.getOrThrow(MedialAxis.of(region)),
                    verify: ({ branches, disks, skeleton, radius }, { bays }) => {
                        assert.deepStrictEqual([branches.length, disks.length], [bays, bays * 2]);
                        assert.closeTo(PathMeasure.of(skeleton).length, bays * (80 - 20), 1e-5);
                        assert.isTrue(Option.exists(radius, ({ min, max }) => close(min, 10) && close(max, 10)));
                        assert.isTrue(disks.every((disk) => close(disk.radius, 10) && close(disk.center.y, 10) && (close(disk.center.x % 100, 10) || close(disk.center.x % 100, 70))));
                    },
                    digest: ({ skeleton }) => skeleton.contours,
                    cost: (bays) => linearithmic(4 * bays),
                }),
            ],
        );
    });

    it('Hilbert packing and box queries', async ({ bench, random }) => {
        const queries = random.fork('queries');
        const probes = Array.makeBy(10_000, () => Box.make({ x: queries.float(0, 950), y: queries.float(0, 950), width: 35, height: 35 }));
        const query = Box.make({ x: 400, y: 400, width: 200, height: 200 });
        const scan = (boxes: readonly Box[], probe: Box) => boxes.flatMap((box, id) => (box.intersects(probe) ? [id] : []));
        await Workload.measure(
            bench,
            [500, 10_000].map((count) => {
                const source = random.fork(`boxes ${count}`);
                const boxes = Array.makeBy(count, () => Box.make({ x: source.float(0, 1000), y: source.float(0, 1000), width: source.float(2, 20), height: source.float(2, 20) }));
                return [count, { boxes, index: SpatialIndex.of(boxes) }] as const;
            }),
            (workload) => [
                workload('SpatialIndex.of boxes', {
                    work: ({ boxes }) => SpatialIndex.of(boxes),
                    verify: (built, { boxes }) => {
                        const hits = normalized(probes.map((probe) => built.search(probe)));
                        assert.strictEqual(built.size, boxes.length);
                        assert.isTrue(hits.some(Array.isReadonlyArrayNonEmpty));
                        assert.deepStrictEqual(
                            hits,
                            probes.map((probe) => scan(boxes, probe)),
                        );
                    },
                    digest: (built) => normalized(probes.map((probe) => built.search(probe))),
                    cost: linearithmic,
                }),
                workload('index.search boxes', {
                    work: ({ index }) => index.search(query),
                    verify: (hits, { boxes }) => {
                        assert.isTrue(Array.isReadonlyArrayNonEmpty(hits));
                        assert.deepStrictEqual(hits.toSorted(Number.Order), scan(boxes, query));
                    },
                    digest: (hits) => hits.toSorted(Number.Order),
                    cost: identity,
                    faster: { than: workload('scan boxes', { work: ({ boxes }) => scan(boxes, query), verify: (hits) => assert.isTrue(Array.isReadonlyArrayNonEmpty(hits)) }), by: () => 1 },
                }),
            ],
        );
    });
});
