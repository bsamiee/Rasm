import { Workload } from '@rasm/bench/workload';
import { MedialAxis } from '@rasm/vector/constructions/medial-axis';
import { minkowski } from '@rasm/vector/constructions/minkowski';
import { Triangulation } from '@rasm/vector/constructions/triangulation';
import { Stroke } from '@rasm/vector/painting/stroke';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { HitTest } from '@rasm/vector/queries/hit-test';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { SpatialIndex } from '@rasm/vector/queries/spatial-index';
import { Region } from '@rasm/vector/region';
import { Array, Number, Option, Predicate, Result, Schema } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const TOLERANCE = Schema.decodeSync(Path.Tolerance)(0.05);
const RADIUS = 10;

// --- [OPERATIONS] ----------------------------------------------------------------------

const close = (actual: number, expected: number, tolerance = 1e-5) => Math.abs(actual - expected) <= tolerance;

const lensArea = (a: number, b: number, distance: number) => a ** 2 * Math.acos((distance ** 2 + a ** 2 - b ** 2) / (2 * distance * a)) + b ** 2 * Math.acos((distance ** 2 + b ** 2 - a ** 2) / (2 * distance * b)) - Math.sqrt((-distance + a + b) * (distance + a - b) * (distance - a + b) * (distance + a + b)) / 2;

// --- [FIXTURES] ------------------------------------------------------------------------

const plan = (rooms: number) =>
    Array.makeBy(rooms, (index) => {
        const x = (index % 25) * 28;
        const y = Math.floor(index / 25) * 22;
        return `M ${x} ${y} h 18 q 6 0 6 6 v 8 c 0 4 -2 4 -6 4 h -18 q -2 0 -2 -4 v -10 q 0 -4 2 -4 z M ${x + 6} ${y} v 7 q 7 0 7 -7`;
    }).join(' ');

const wave = (points: number, height: number) => Path.fromPolygons([Array.makeBy(points, (index) => Point.of(index, height * Math.sin(index / 9)))], { closed: false });

const rect = (x: number, y: number, size: { readonly width: number; readonly height: number }) => Path.fromShape({ _tag: 'Rect', x, y, ...size });

const diskField = (count: number) => Array.makeBy(count, (index) => Region.of(Path.fromShape({ _tag: 'Circle', cx: (index % 5) * 15 + (Math.floor(index / 5) % 20) * 100, cy: Math.floor(index / 100) * 50, r: RADIUS })));

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/vector', () => {
    it('drawing opened from SVG path data', async ({ bench }) => {
        const unit = Schema.decodeSync(Path.Svg)(plan(1)).signedArea();
        await Workload.measure(
            bench,
            [50, 500].map((rooms) => [rooms, { rooms, source: plan(rooms), path: Schema.decodeSync(Path.Svg)(plan(rooms)) }] as const),
            (workload) => [
                workload('Path.Svg rooms', { work: ({ source }) => Schema.decodeSync(Path.Svg)(source), verify: (path, { rooms }) => assert.closeTo(path.signedArea(), unit * rooms, 1e-5), digest: (path) => path.contours }),
                workload('path.flatten rooms', {
                    work: ({ path }) => path.flatten(TOLERANCE),
                    verify: (flat, { path }) => {
                        const { length } = PathMeasure.of(path);
                        assert.isTrue(flat.contours.every(({ segments }) => segments.every(Path.Command.$is('Line'))));
                        assert.closeTo(PathMeasure.of(flat).length, length, length * 0.01);
                    },
                    digest: (flat) => flat.contours,
                }),
            ],
        );
    });

    it('one frame of a chart line in motion', async ({ bench }) => {
        await Workload.measure(
            bench,
            [100, 1000].map((points) => [points, { points, morph: Result.getOrThrow(Path.morph(wave(points, 40), wave(points, -20))) }] as const),
            (workload) => [workload('Path.morph frame points', { work: ({ morph }) => morph(0.25).toSvg({ digits: 2 }), verify: (data, { points }) => assert.closeTo(Option.getOrThrow(Schema.decodeSync(Path.Svg)(data).bounds()).width, points - 1, 1e-9) })],
        );
    });

    it('one pointer move over the marks of a chart', async ({ bench, random }) => {
        const source = random.fork('marks');
        await Workload.measure(
            bench,
            [100, 10_000].map((count) => {
                const centers = Array.makeBy(count, () => Point.of(source.float(0, 1000), source.float(0, 1000)));
                const target = Point.of(source.float(0, 1000), source.float(0, 1000));
                return [count, { target, marks: HitTest.of(centers, (center) => HitTest.Mark.cases.Disk.make({ center, radius: 2 })), least: Number.ReducerMin.combineAll(centers.map((center) => Math.max(0, Point.distance(center, target) - 2))) }] as const;
            }),
            (workload) => [workload('marks.nearest disks', { work: ({ marks, target }) => marks.nearest(target), verify: (hit, { least }) => assert.closeTo(Option.getOrThrow(hit).distance, least, 1e-9) })],
        );
    });

    it('curve-preserving boolean sweep', async ({ bench }) => {
        const clusterArea = 5 * Math.PI * RADIUS ** 2 - 4 * lensArea(RADIUS, RADIUS, 15);
        await Workload.measure(
            bench,
            [20, 200].map((count) => [count, { clusters: count / 5, disks: diskField(count) }] as const),
            (workload) => [workload('Region.unionAll disks', { work: ({ disks }) => Math.abs(Region.unionAll(disks).path.signedArea()), verify: (area, { clusters }) => assert.closeTo(area, clusterArea * clusters, 1e-5 * clusterArea * clusters) })],
        );
    });

    it('curve-preserving stroke offset', async ({ bench }) => {
        const stroke = Stroke.make({ width: 2.5, cap: 'round', join: Path.Join.cases.Round.make({}) });
        const outer = RADIUS + stroke.width / 2;
        const inner = RADIUS - stroke.width / 2;
        const ring = Math.PI * (outer ** 2 - inner ** 2);
        const shared = lensArea(outer, outer, 15) - 2 * lensArea(outer, inner, 15) + lensArea(inner, inner, 15);
        await Workload.measure(
            bench,
            [1, 10].map((count) => [count, { area: count * ring - (count - 1) * shared, contours: Array.makeBy(count, (index) => Path.fromShape({ _tag: 'Circle', cx: index * 15, cy: 0, r: RADIUS })).flatMap((path) => path.contours) }] as const),
            (workload) => [workload('stroke.outline contours', { work: ({ contours }) => Math.abs(stroke.outline(Path.make({ contours })).path.signedArea()), verify: (output, { area }) => assert.closeTo(output, area, 1e-5 * area) })],
        );
    });

    it('Minkowski sums and triangulation of a plate with holes', async ({ bench }) => {
        const pattern = Region.of(rect(0, 0, { width: 2, height: 2 }));
        await Workload.measure(
            bench,
            [5, 50].map((holes) => {
                const size = { width: 10 * 20 + 20, height: Math.ceil(holes / 10) * 20 + 20 };
                const path = Path.concat(rect(0, 0, size), ...Array.makeBy(holes, (index) => rect((index % 10) * 20 + 10, Math.floor(index / 10) * 20 + 10, { width: 10, height: 10 })));
                return [holes, { holes, region: Region.of(path, 'evenodd'), area: size.width * size.height - holes * 100, swept: (size.width + 2) * (size.height + 2) - holes * (10 - 2) ** 2 }] as const;
            }),
            (workload) => [
                workload('minkowski holes', { work: ({ region }) => Result.getOrThrow(minkowski(region, pattern, { tolerance: TOLERANCE })).area(), verify: (output, { swept }) => assert.closeTo(output, swept, 1e-5) }),
                workload('Triangulation.of holes', {
                    work: ({ region }) => Triangulation.of(region, TOLERANCE),
                    verify: ({ vertices, indices, deviation }, { holes, area }) => {
                        assert.deepStrictEqual([vertices.length, indices.length], [4 + 4 * holes, 3 * (2 + 6 * holes)]);
                        assert.isBelow(deviation, 1e-5);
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
                    digest: ({ branches }) => branches.map(({ path }) => path.contours),
                }),
            ],
        );
    });

    it('Hilbert packing of the boxes of a drawing', async ({ bench, random }) => {
        const query = Box.make({ x: 400, y: 400, width: 200, height: 200 });
        await Workload.measure(
            bench,
            [500, 10_000].map((count) => {
                const source = random.fork(`boxes ${count}`);
                const boxes = Array.makeBy(count, () => Box.make({ x: source.float(0, 1000), y: source.float(0, 1000), width: source.float(2, 20), height: source.float(2, 20) }));
                const selected = boxes.flatMap(({ x, y, width, height }, id) => (Math.max(x, 400) <= Math.min(x + width, 600) && Math.max(y, 400) <= Math.min(y + height, 600) ? [id] : []));
                return [count, { boxes, selected }] as const;
            }),
            (workload) => [
                workload('SpatialIndex.of boxes', {
                    work: ({ boxes }) => SpatialIndex.of([...boxes.entries()], ([, box]) => box),
                    verify: (built, { selected }) =>
                        assert.deepStrictEqual(
                            built
                                .search(query)
                                .map(([id]) => id)
                                .toSorted(Number.Order),
                            selected,
                        ),
                    digest: (built) =>
                        built
                            .search(query)
                            .map(([id]) => id)
                            .toSorted(Number.Order),
                }),
            ],
        );
    });
});
