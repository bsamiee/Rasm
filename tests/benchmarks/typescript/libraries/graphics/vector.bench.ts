import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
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
import { Array, Number, Option, Predicate, Result, Schema } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = { rooms: Array.make(50, 500), disks: Array.make(50, 1000), holes: Array.make(5, 50), bays: Array.make(2, 20), boxes: Array.make(500, 10_000) };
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
    points: path.contours.flatMap(({ start, segments }) => [
        start,
        ...segments.flatMap(
            Path.Segment.match({
                Line: ({ to }) => [to],
                Quad: ({ control, to }) => [control, to],
                Cubic: ({ control1, control2, to }) => [control1, control2, to],
            }),
        ),
    ]),
});

const lensArea = (a: number, b: number, distance: number) => a ** 2 * Math.acos((distance ** 2 + a ** 2 - b ** 2) / (2 * distance * a)) + b ** 2 * Math.acos((distance ** 2 + b ** 2 - a ** 2) / (2 * distance * b)) - Math.sqrt((-distance + a + b) * (distance + a - b) * (distance - a + b) * (distance + a + b)) / 2;

const chordPrimitive = (radius: number, x: number) => x * Math.sqrt(radius ** 2 - x ** 2) + radius ** 2 * Math.asin(x / radius);

const normalized = (hits: readonly (readonly number[])[]) => hits.map((ids) => ids.toSorted(Number.Order));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/vector', () => {
    it('path curve walk and flattening', async ({ bench }) => {
        const rows = Array.map(
            Array.make(
                { size: '400 polygon edges', expected: [-100, -100, 200, 200], path: Path.fromPolygons([Array.makeBy(400, (index) => Point.polar((2 * Math.PI * index) / 400, 100))]) },
                { size: '500 plan rooms', expected: [-2, 0, 698, 436], path: Schema.decodeSync(Path.Svg)(plan(500)) },
            ),
            ({ size, expected, path }) => {
                const length = PathMeasure.of(path).length;
                return [
                    BenchmarkCase.sync(bench, `path.bounds ${size}`, { work: () => bounds(path), validate: (box) => assert.isTrue(boxValues(box).every((value, index) => close(value, Array.getUnsafe(expected, index)))), fingerprint: boxValues }),
                    BenchmarkCase.sync(bench, `path.transform ${size}`, {
                        work: () => path.transform(TRANSFORM),
                        validate: (output) => {
                            const source = pathShape(path);
                            const transformed = pathShape(output);
                            assert.deepStrictEqual(transformed.structure, source.structure);
                            assert.strictEqual(transformed.points.length, source.points.length);
                            assert.isTrue(Array.zipWith(source.points, transformed.points, (point, actual) => close(actual.x, TRANSFORM.a * point.x + TRANSFORM.c * point.y + TRANSFORM.e) && close(actual.y, TRANSFORM.b * point.x + TRANSFORM.d * point.y + TRANSFORM.f)).every(Boolean));
                            assert.closeTo(output.signedArea(), path.signedArea() * (TRANSFORM.a * TRANSFORM.d - TRANSFORM.b * TRANSFORM.c), 1e-5);
                        },
                        fingerprint: pathShape,
                    }),
                    BenchmarkCase.sync(bench, `path.flatten ${size}`, {
                        work: () => path.flatten(TOLERANCE),
                        validate: (output) => {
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
                        fingerprint: pathShape,
                    }),
                ];
            },
        );
        await Oracle.scale(bench, rows);
    });

    it('SVG parse and analytic path measure', async ({ bench }) => {
        const unit = PathMeasure.of(Schema.decodeSync(Path.Svg)(plan(1))).length;
        const rows = Array.map(SIZES.rooms, (rooms) => {
            const source = plan(rooms);
            return [BenchmarkCase.sync(bench, `path.svg-parse+measure ${rooms} rooms`, { work: () => PathMeasure.of(Schema.decodeSync(Path.Svg)(source)).length, validate: (length) => assert.closeTo(length, unit * rooms, 1e-5) })];
        });
        await Oracle.scale(bench, rows);
    });

    it('curve-preserving boolean sweep', async ({ bench }) => {
        const clusterArea = 5 * Math.PI * RADIUS ** 2 - 4 * lensArea(RADIUS, RADIUS, 15);
        const chord = (from: number, to: number) => chordPrimitive(RADIUS, to) - chordPrimitive(RADIUS, from);
        const cutArea = clusterArea - chord(-10, -8) - 4 * chord(5, 7);
        const rows = Array.map(SIZES.disks, (count) => {
            const disks = diskField(count);
            const expected = (clusterArea * count) / 5;
            const union = Region.unionAll(disks);
            const cutters = Region.of(
                Path.concat(
                    ...disks.map(({ path }) => {
                        const { x, y } = bounds(path);
                        return rect(x, y - 2, { width: 2, height: 24 });
                    }),
                ),
            );
            return [
                BenchmarkCase.sync(bench, `Region.unionAll ${count} disks`, { work: () => Math.abs(Region.unionAll(disks).path.signedArea()), validate: (area) => assert.closeTo(area, expected, 1e-5 * expected) }),
                BenchmarkCase.sync(bench, `region.combine ${count} disks`, { work: () => Math.abs(union.combine(cutters, 'difference').path.signedArea()), validate: (area) => assert.closeTo(area, (cutArea * count) / 5, 1e-5 * expected) }),
            ];
        });
        await Oracle.scale(bench, rows);
    });

    it('curve-preserving stroke offset', { timeout: 900_000 }, async ({ bench }) => {
        const stroke = Stroke.make({ width: 2.5, cap: 'round', join: Path.Join.cases.Round.make({}) });
        const outer = RADIUS + stroke.width / 2;
        const inner = RADIUS - stroke.width / 2;
        const reference = 5 * Math.PI * (outer ** 2 - inner ** 2) - 4 * (lensArea(outer, outer, 15) - 2 * lensArea(outer, inner, 15) + lensArea(inner, inner, 15));
        const rows = Array.map(SIZES.disks, (count) => {
            const source = Path.concat(...diskField(count).map(({ path }) => path));
            return [BenchmarkCase.sync(bench, `stroke.outline ${count} contours`, { work: () => Math.abs(stroke.outline(Path.make({ contours: source.contours })).path.signedArea()), validate: (area) => assert.closeTo(area, (reference * count) / 5, (1e-5 * reference * count) / 5) })];
        });
        await Oracle.scale(bench, rows);
    });

    it('fill rules, Minkowski sums, and triangulation', async ({ bench }) => {
        const sweep = Region.of(rect(0, 0, { width: 2, height: 2 }));
        const rows = Array.map(SIZES.holes, (count) => {
            const width = 10 * 20 + 20;
            const height = Math.ceil(count / 10) * 20 + 20;
            const path = Path.concat(rect(0, 0, { width, height }), ...Array.makeBy(count, (index) => rect((index % 10) * 20 + 10, Math.floor(index / 10) * 20 + 10, { width: 10, height: 10 })));
            const region = Region.of(path, 'evenodd');
            const area = width * height - count * 100;
            return [
                BenchmarkCase.sync(bench, `region.resolve ${count} holes`, { work: () => Region.of(path, 'evenodd').resolve().path.signedArea(), validate: (result) => assert.closeTo(Math.abs(result), area, 1e-5) }),
                BenchmarkCase.sync(bench, `region.minkowski ${count} holes`, { work: () => region.minkowski(sweep, { tolerance: TOLERANCE }).area(), validate: (result) => assert.closeTo(result, (width + 2) * (height + 2) - count * (10 - 2) ** 2, 1e-5) }),
                BenchmarkCase.sync(bench, `Triangulation.of ${count} holes`, {
                    work: () => Triangulation.of(region, TOLERANCE),
                    validate: (result) => {
                        assert.deepStrictEqual([result.vertices.length, result.indices.length], [4 + 4 * count, 3 * (2 + 6 * count)]);
                        assert.isBelow(result.deviation, 1e-5);
                        assert.isTrue(result.indices.every((index) => index >= 0 && index < result.vertices.length));
                        assert.closeTo(
                            Number.sumAll(
                                Array.chunksOf(result.indices, 3)
                                    .filter(Predicate.isTupleOf(3))
                                    .map(([i, j, k]) => {
                                        const a = Array.getUnsafe(result.vertices, i);
                                        const b = Array.getUnsafe(result.vertices, j);
                                        const c = Array.getUnsafe(result.vertices, k);
                                        return Math.abs((b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)) / 2;
                                    }),
                            ),
                            area,
                            1e-5,
                        );
                    },
                    fingerprint: (result) => [result.vertices, result.indices],
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });

    it('medial axis of floorplan bays', async ({ bench }) => {
        const rows = Array.map(SIZES.bays, (count) => {
            const region = Region.of(Path.concat(...Array.makeBy(count, (index) => rect(index * 100, 0, { width: 80, height: 20 }))));
            return [
                BenchmarkCase.sync(bench, `MedialAxis.of ${count} bays`, {
                    work: () => Result.getOrThrow(MedialAxis.of(region)),
                    validate: (result) => {
                        assert.deepStrictEqual([result.branches.length, result.disks.length], [count, count * 2]);
                        assert.closeTo(PathMeasure.of(result.skeleton).length, count * (80 - 20), 1e-5);
                        assert.isTrue(Option.exists(result.radius, ({ min, max }) => close(min, 10) && close(max, 10)));
                        assert.isTrue(result.disks.every(({ center, radius }) => close(radius, 10) && close(center.y, 10) && (close(center.x % 100, 10) || close(center.x % 100, 70))));
                    },
                    fingerprint: (result) => result.skeleton.contours,
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });

    it('Hilbert packing and box queries', async ({ bench, random }) => {
        const queries = random.fork('queries');
        const probes = Array.makeBy(10_000, () => Box.make({ x: queries.float(0, 950), y: queries.float(0, 950), width: 35, height: 35 }));
        const query = Box.make({ x: 400, y: 400, width: 200, height: 200 });
        const rows = Array.map(SIZES.boxes, (count) => {
            const source = random.fork(`boxes ${count}`);
            const boxes = Array.makeBy(count, () => Box.make({ x: source.float(0, 1000), y: source.float(0, 1000), width: source.float(2, 20), height: source.float(2, 20) }));
            const scan = (probe: Box) => boxes.flatMap((box, id) => (box.intersects(probe) ? [id] : []));
            const index = SpatialIndex.of(boxes);
            const expected = scan(query);
            return [
                BenchmarkCase.sync(bench, `SpatialIndex.of ${count} boxes`, {
                    work: () => SpatialIndex.of(boxes),
                    validate: (built) => {
                        const hits = normalized(probes.map((probe) => built.search(probe)));
                        assert.strictEqual(built.size, count);
                        assert.isTrue(hits.some(Array.isReadonlyArrayNonEmpty));
                        assert.deepStrictEqual(hits, probes.map(scan));
                    },
                    fingerprint: (built) => normalized(probes.map((probe) => built.search(probe))),
                }),
                BenchmarkCase.sync(bench, `index.search ${count} boxes`, {
                    work: () => index.search(query),
                    validate: (hits) => {
                        assert.isTrue(Array.isReadonlyArrayNonEmpty(hits));
                        assert.deepStrictEqual(hits.toSorted(Number.Order), expected);
                    },
                    fingerprint: (hits) => hits.toSorted(Number.Order),
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });
});
