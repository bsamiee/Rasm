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
import { Array, Equivalence, Number, Option, Predicate, Result, Schema } from 'effect';
import { describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TOLERANCE = Schema.decodeSync(Path.Tolerance)(0.05);
const TRANSFORM = Schema.decodeSync(Transform.Svg)('translate(12,-8) rotate(20) scale(1.25,.85)');

// --- [OPERATIONS] ----------------------------------------------------------------------

const segmentCount = (path: Path) => Number.sumAll(path.contours.map(({ segments }) => segments.length));

const plan = (rooms: number) =>
    Array.makeBy(rooms, (index) => {
        const x = (index % 25) * 28;
        const y = Math.floor(index / 25) * 22;
        return `M ${x} ${y} h 18 q 6 0 6 6 v 8 c 0 4 -2 4 -6 4 h -18 q -2 0 -2 -4 v -10 q 0 -4 2 -4 z M ${x + 6} ${y} v 7 q 7 0 7 -7`;
    }).join(' ');

const rect = (x: number, y: number, size: { readonly width: number; readonly height: number }) => Path.fromShape({ _tag: 'Rect', x, y, ...size });

const diskField = (count: number) => Array.makeBy(count, (index) => Region.of(Path.fromShape({ _tag: 'Circle', cx: (index % 5) * 15 + (Math.floor(index / 5) % 20) * 100, cy: Math.floor(index / 100) * 50, r: 10 })));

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
    it('polygon and curved architectural path hot paths', async ({ bench }) => {
        const fixtures = Array.make(
            { label: '400-edge polygon', expected: [-100, -100, 200, 200], path: Path.fromPolygons([Array.makeBy(400, (index) => Point.polar((2 * Math.PI * index) / 400, 100))]) },
            { label: '500-room mixed cubic/quad plan', expected: [-2, 0, 698, 436], path: Schema.decodeSync(Path.Svg)(plan(500)) },
        );
        const rows = Array.map(fixtures, ({ label, expected, path }) => {
            const originalLength = PathMeasure.of(path).length;
            return [
                BenchmarkCase.sync(bench, `path.bounds ${label}`, { work: () => bounds(path), validate: (box) => boxValues(box).every((value, index) => close(value, Array.getUnsafe(expected, index))) && box.width > 0 && box.height > 0, fingerprint: boxValues }),
                BenchmarkCase.sync(bench, `path.transform ${label}`, {
                    work: () => path.transform(TRANSFORM),
                    validate: (output) => {
                        const source = pathShape(path);
                        const transformed = pathShape(output);
                        return (
                            Equivalence.Array(Equivalence.Struct({ closed: Equivalence.Boolean, tags: Equivalence.Array(Equivalence.String) }))(source.structure, transformed.structure) &&
                            source.points.length === transformed.points.length &&
                            Array.zipWith(source.points, transformed.points, (point, actual) => close(actual.x, TRANSFORM.a * point.x + TRANSFORM.c * point.y + TRANSFORM.e) && close(actual.y, TRANSFORM.b * point.x + TRANSFORM.d * point.y + TRANSFORM.f)).every(Boolean) &&
                            close(output.signedArea(), path.signedArea() * (TRANSFORM.a * TRANSFORM.d - TRANSFORM.b * TRANSFORM.c))
                        );
                    },
                    fingerprint: pathShape,
                }),
                BenchmarkCase.sync(bench, `path.flatten ${label}`, {
                    work: () => path.flatten(TOLERANCE),
                    validate: (output) =>
                        output.contours.length === path.contours.length &&
                        Array.zipWith(
                            path.contours,
                            output.contours,
                            (source, flat) => source.closed === flat.closed && Point.distance(source.start, flat.start) < 1e-8 && Point.distance(source.segments.at(-1)?.to ?? source.start, flat.segments.at(-1)?.to ?? flat.start) < 1e-8 && flat.segments.every(({ _tag }) => _tag === 'Line'),
                        ).every(Boolean) &&
                        segmentCount(output) >= segmentCount(path) &&
                        Math.abs(
                            Number.sumAll(
                                output.contours.map(({ start, closed, segments }) => {
                                    const points = [start, ...segments.map(({ to }) => to)];
                                    return Number.sumAll(Array.window(closed ? [...points, start] : points, 2).map(([a, b]) => Math.hypot(a.x - b.x, a.y - b.y)));
                                }),
                            ) - originalLength,
                        ) <
                            originalLength * 0.01,
                    fingerprint: pathShape,
                }),
            ];
        });
        const results = await bench.compare(...rows.flat());
        Oracle.scale(results, rows);
    });

    it('SVG parse and analytic path measure', async ({ bench }) => {
        const rows = Array.map(Array.make(50, 500), (rooms) => {
            const source = plan(rooms);
            const expected = PathMeasure.of(Schema.decodeSync(Path.Svg)(plan(1))).length * rooms;
            return [BenchmarkCase.sync(bench, `path.svg-parse + measure ${rooms} rooms`, { work: () => PathMeasure.of(Schema.decodeSync(Path.Svg)(source)).length, validate: (length) => close(length, expected) })];
        });
        const results = await bench.compare(...rows.flat());
        Oracle.scale(results, rows);
    });

    it('curve-preserving unions and differences', async ({ bench }) => {
        const radius = 10;
        const clusterArea = 5 * Math.PI * radius ** 2 - 4 * lensArea(radius, radius, 15);
        const chord = (from: number, to: number) => chordPrimitive(radius, to) - chordPrimitive(radius, from);
        const cutArea = clusterArea - chord(-10, -8) - 4 * chord(5, 7);
        const rows = Array.map(Array.make(50, 1000), (count) => {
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
                BenchmarkCase.sync(bench, `region.union ${count} overlapping Bézier disks`, { work: () => Math.abs(Region.unionAll(disks).path.signedArea()), validate: (area) => close(area, expected, 1e-5 * expected) }),
                BenchmarkCase.sync(bench, `region.difference ${count} disk cutouts`, { work: () => Math.abs(union.combine(cutters, 'difference').path.signedArea()), validate: (area) => close(area, (cutArea * count) / 5, 1e-5 * expected) && area > 0 && area < expected }),
            ];
        });
        const results = await bench.compare(...rows.flat());
        Oracle.scale(results, rows);
    });

    it('curve-preserving stroke offset', { timeout: 900_000 }, async ({ bench }) => {
        const stroke = Stroke.make({ width: 2.5, cap: 'round', join: Path.Join.cases.Round.make({}) });
        const outer = 10 + stroke.width / 2;
        const inner = 10 - stroke.width / 2;
        const reference = 5 * Math.PI * (outer ** 2 - inner ** 2) - 4 * (lensArea(outer, outer, 15) - 2 * lensArea(outer, inner, 15) + lensArea(inner, inner, 15));
        const rows = Array.map(Array.make(50, 1000), (count) => {
            const source = Path.concat(...diskField(count).map(({ path }) => path));
            const expected = (reference * count) / 5;
            return [BenchmarkCase.sync(bench, `stroke.outline ${count} curved contours`, { work: () => Math.abs(stroke.outline(Path.make({ contours: source.contours })).path.signedArea()), validate: (area) => close(area, expected, 1e-5 * expected) && area > count })];
        });
        const results = await bench.compare(...rows.flat());
        Oracle.scale(results, rows);
    });

    it('polygon fill rules, Minkowski sums and triangulation', async ({ bench }) => {
        const sweep = Region.of(rect(0, 0, { width: 2, height: 2 }));
        const rows = Array.map(Array.make(5, 50), (count) => {
            const columns = 10;
            const width = columns * 20 + 20;
            const height = Math.ceil(count / columns) * 20 + 20;
            const cutouts = Array.makeBy(count, (index) => rect((index % columns) * 20 + 10, Math.floor(index / columns) * 20 + 10, { width: 10, height: 10 }));
            const path = Path.concat(rect(0, 0, { width, height }), ...cutouts);
            const region = Region.of(path, 'evenodd');
            const area = width * height - count * 100;
            const expandedArea = (width + 2) * (height + 2) - count * (10 - 2) ** 2;
            return [
                BenchmarkCase.sync(bench, `region.resolve evenodd ${count} holes`, { work: () => Region.of(path, 'evenodd').resolve().path.signedArea(), validate: (result) => close(Math.abs(result), area) }),
                BenchmarkCase.sync(bench, `region.minkowski ${count} holes`, { work: () => region.minkowski(sweep, { tolerance: TOLERANCE }).area(), validate: (result) => close(result, expandedArea) && result > area }),
                BenchmarkCase.sync(bench, `triangulation ${count} holes`, {
                    work: () => Triangulation.of(region, TOLERANCE),
                    validate: (result) =>
                        result.vertices.length === 4 + 4 * count &&
                        result.indices.length === 3 * (2 + 6 * count) &&
                        Array.isReadonlyArrayNonEmpty(result.indices) &&
                        result.deviation < 1e-5 &&
                        Array.min(result.indices, Number.Order) >= 0 &&
                        Array.max(result.indices, Number.Order) < result.vertices.length &&
                        close(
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
                        ),
                    fingerprint: (result) => [result.vertices, result.indices],
                }),
            ];
        });
        const results = await bench.compare(...rows.flat());
        Oracle.scale(results, rows);
    });

    it('medial-axis and Hilbert spatial index', async ({ bench, random }) => {
        const queries = Array.makeBy(10_000, () => Box.make({ x: random.float(0, 950), y: random.float(0, 950), width: 35, height: 35 }));
        const axisCases = Array.map(Array.make(1, 20), (count) => {
            const region = Region.of(Path.concat(...Array.makeBy(count, (index) => rect(index * 100, 0, { width: 80, height: 20 }))));
            return [
                BenchmarkCase.sync(bench, `medial-axis ${count} floorplan bays`, {
                    work: () => Result.getOrThrow(MedialAxis.of(region)),
                    validate: (result) =>
                        result.branches.length === count &&
                        result.disks.length === count * 2 &&
                        close(PathMeasure.of(result.skeleton).length, count * (80 - 20)) &&
                        Option.exists(result.radius, ({ min, max }) => close(min, 10) && close(max, 10)) &&
                        result.disks.every(({ center, radius }) => close(radius, 10) && close(center.y, 10) && (close(center.x % 100, 10) || close(center.x % 100, 70))),
                    fingerprint: (result) => result.skeleton.contours,
                }),
            ];
        });
        const indexCases = Array.map(Array.make(500, 10_000), (count) => {
            const source = random.fork(`features ${count}`);
            const boxes = Array.makeBy(count, () => Box.make({ x: source.float(0, 1000), y: source.float(0, 1000), width: source.float(2, 20), height: source.float(2, 20) }));
            const indexed = boxes.map((box, id) => ({ box, id }));
            const expected = queries.map((query) => indexed.filter(({ box }) => box.intersects(query)).map(({ id }) => id));
            return [
                BenchmarkCase.sync(bench, `spatial-index build + 10k bbox queries on ${count} features`, {
                    work: () => {
                        const index = SpatialIndex.of(boxes);
                        return queries.map((box) => index.search(box));
                    },
                    validate: (actual) => expected.some(Array.isReadonlyArrayNonEmpty) && Equivalence.Array(Equivalence.Array(Equivalence.Number))(normalized(actual), expected),
                    fingerprint: normalized,
                }),
            ];
        });
        const results = await bench.compare(...axisCases.flat(), ...indexCases.flat());
        Oracle.scale(results, axisCases);
        Oracle.scale(results, indexCases);
    });
});
