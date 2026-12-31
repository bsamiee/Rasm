import { assert, describe, it } from '@effect/vitest';
import { Stroke } from '@rasm/vector/painting/stroke';
import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { Transform } from '@rasm/vector/primitives/transform';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { Array, Number, Option, Result, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const BEND = Path.fromPolygons([[Point.zero, Point.of(10, 0), Point.of(10, 10)]], { closed: false });
const LINE = Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 20, y2: 0 });

const TAPERED = Stroke.make({
    width: 4,
    profile: Stroke.Profile.cases.Variable.make({
        stops: [
            { position: 0, width: 0.25, smooth: true },
            { position: 1, width: 1, smooth: true },
        ],
    }),
});

// --- [TESTS] ---------------------------------------------------------------------------

describe(Stroke, () => {
    it('outlines a closed path as a hollow frame', () => {
        const outline = Stroke.make({ width: 4 }).outline(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: 20, height: 20 }));
        assert.closeTo(outline.area(), 24 ** 2 - 16 ** 2, 1e-3);
        assert.deepStrictEqual(
            [Point.of(1, 10), Point.of(10, 10)].map((point) => outline.contains(point)),
            [true, false],
        );
    });

    it.each([
        { cap: 'butt', area: 80 },
        { cap: 'square', area: 80 + 2 * 2 * 4 },
        { cap: 'round', area: 80 + Math.PI * 2 ** 2 },
    ] as const)('ends a line of width 4 in $cap caps', ({ cap, area }) => {
        assert.closeTo(Stroke.make({ width: 4, cap }).outline(LINE).area(), area, 1e-4);
    });

    it.each([
        { line: 'a line shorter than it is wide', width: 100, from: Point.of(73.94982868523795, 32.18046512090623), turn: 2.1894645503091885, length: 14.217123945344763, array: [20] as const, area: Math.PI * 50 ** 2 + 100 * 14.217123945344763 },
        { line: 'a line a hundredth as long as it is wide', width: 100, from: Point.zero, turn: 0, length: 1, array: [20] as const, area: Math.PI * 50 ** 2 + 100 },
        { line: 'each dot of a dotted line', width: 2, from: Point.of(17.856686011821353, 60.09047662843506), turn: 5.497403621886733, length: 28, array: [0, 5] as const, area: 6 * Math.PI },
    ])('keeps both round caps of $line', ({ width, from, turn, length, array, area }) => {
        const line = Path.fromPolygons([[from, Point.add(from, Point.polar(turn, length))]], { closed: false });
        assert.closeTo(
            Stroke.make({ width, cap: 'round', pattern: Stroke.Dash.cases.Dashed.make({ array, offset: 0 }) })
                .outline(line)
                .area(),
            area,
            area * 1e-5,
        );
    });

    it('rounds caps to the precision of binary32', () => {
        const outline = PathMeasure.of(Stroke.make({ width: 20, cap: 'round' }).outline(LINE).path);
        const arc = Array.makeBy(33, (step) => Point.add(Point.of(20, 0), Point.polar(((step - 16) * Math.PI) / 32, 10)));
        assert.deepStrictEqual(
            arc.filter((point) => Option.getOrThrow(outline.closest(point)).distance > 10 * 2 ** -24),
            [],
        );
    });

    it.each([
        { pattern: 'an odd pattern twice over, its start moved ahead', array: [10] as const, offset: -5, spans: [5, 25, 45, 65, 85].map((from) => [from, from + 10]) },
        {
            pattern: 'a pattern from inside its first dash to the end of the line',
            array: [10, 10] as const,
            offset: 5,
            spans: [
                [0, 5],
                [15, 25],
                [35, 45],
                [55, 65],
                [75, 85],
                [95, 100],
            ],
        },
    ])('draws $pattern', ({ array, offset, spans }) => {
        const dashes = Stroke.make({ pattern: Stroke.Dash.cases.Dashed.make({ array, offset }) })
            .dash(Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 100, y2: 0 }))
            .toPolygons();
        assert.deepStrictEqual(
            dashes.map((dash) => dash.map(({ x }) => Number.round(x, 9))),
            spans,
        );
    });

    it.each([
        { dot: 'a disk under round caps, on a slant', cap: 'round', turn: 0.7, area: 6 * Math.PI },
        { dot: 'a square along the line under square caps', cap: 'square', turn: 0.7, area: 6 * 4 },
        { dot: 'nothing under butt caps', cap: 'butt', turn: 0, area: 0 },
    ] as const)('draws a dash of no length as $dot', ({ cap, turn, area }) => {
        const line = Path.fromPolygons([[Point.zero, Point.polar(turn, 28)]], { closed: false });
        const dottedPen = Stroke.make({ width: 2, cap, pattern: Stroke.Dash.cases.Dashed.make({ array: [0, 5], offset: 0 }) });
        const areas = [1, 1 / 1000].flatMap((size) => {
            const pen = dottedPen.scale(size);
            const scaledLine = line.transform(Transform.scale(size));
            return [pen.outline(scaledLine), Stroke.make({ width: pen.width, cap }).outline(pen.dash(scaledLine))].map((region) => region.area() / size ** 2);
        });
        assert.isAtMost(Number.ReducerMax.combineAll(areas.map((measuredArea) => Math.abs(measuredArea - area))), 1e-2);
    });

    it('scales its width and dashes with what it is drawn on', () => {
        const pen = Stroke.make({ width: 2, pattern: Stroke.Dash.cases.Dashed.make({ array: [3, 1], offset: 1 }) });
        const small = pen.outline(BEND).area();
        const large = pen
            .scale(3)
            .outline(BEND.transform(Transform.scale(3)))
            .area();
        assert.closeTo(large, small * 9, 1e-6);
    });

    it('fits a whole number of dashes to each side, half a dash on either side of a corner', () => {
        const stroke = Stroke.make({ pattern: Stroke.Dash.cases.Dashed.make({ array: [6, 4], offset: 1, alignment: 'corners' }) });
        assert.deepStrictEqual(stroke.dash(Path.fromPolygons([[Point.zero, Point.of(20, 0), Point.of(20, 10)]], { closed: false })).toPolygons(), [
            [Point.zero, Point.of(3, 0)],
            [Point.of(7, 0), Point.of(13, 0)],
            [Point.of(17, 0), Point.of(20, 0), Point.of(20, 3)],
            [Point.of(20, 7), Point.of(20, 10)],
        ]);
    });

    it.each([
        { side: 'inside its bend, toward y', distance: 2, run: [Point.of(0, 2), Point.of(8, 2), Point.of(8, 10)] },
        { side: 'outside its bend, to a miter', distance: -2, run: [Point.of(0, -2), Point.of(12, -2), Point.of(12, 10)] },
    ])('runs beside an open line $side', ({ distance, run }) => {
        const polygons = Stroke.make({}).parallel(BEND, distance).toPolygons();
        assert.deepStrictEqual(
            polygons.map((points) => points.map(({ x, y }) => Point.of(Number.round(x, 9), Number.round(y, 9)))),
            [run],
        );
    });

    it('runs beside a bend by its join', () => {
        const { length } = PathMeasure.of(Stroke.make({ join: Path.Join.cases.Round.make({}) }).parallel(BEND, -2));
        assert.closeTo(length, 10 + 10 + Math.PI, 1e-5);
    });

    it('widens a line along its profile', () => {
        const outline = TAPERED.outline(LINE);
        assert.deepStrictEqual(
            [Point.of(1, 0.3), Point.of(1, 1.2), Point.of(19, 1.5), Point.of(19, 2.3)].map((point) => outline.contains(point)),
            [true, false, true, false],
        );
    });

    it('normalizes the units of a stroke width, dash lengths, and its offset to pixels', () => {
        const stroke = Stroke.make({ width: 4, cap: 'round', join: Path.Join.cases.Bevel.make({}), pattern: Stroke.Dash.cases.Dashed.make({ array: [6, 4], offset: 2 }) });
        assert.deepStrictEqual(Schema.decodeSync(Stroke.Attributes)({ 'stroke-width': '3pt', 'stroke-linecap': 'round', 'stroke-linejoin': 'bevel', 'stroke-dasharray': '4.5pt, 3pt', 'stroke-dashoffset': '1.5pt' }), stroke);
        assert.deepStrictEqual(Schema.encodeSync(Stroke.Attributes)(stroke), { 'stroke-width': '4px', 'stroke-linecap': 'round', 'stroke-linejoin': 'bevel', 'stroke-dasharray': '6px,4px', 'stroke-dashoffset': '2px' });
    });

    it.each(['none', '0 0'])('reads the dash array %s as a solid stroke', (array) => {
        assert.strictEqual(Schema.decodeSync(Stroke.Attributes)({ 'stroke-dasharray': array }).pattern._tag, 'Solid');
    });

    it.each([
        { attributes: { 'stroke-width': '10%' }, name: 'stroke-width', reason: 'absolute CSS length' },
        { attributes: { 'stroke-width': '2px', 'stroke-miterlimit': '0.5' }, name: 'stroke-miterlimit', reason: 'greater than or equal to 1' },
        { attributes: { 'stroke-dasharray': '4, -1' }, name: 'stroke-dasharray', reason: 'greater than or equal to 0' },
    ] as const)('says which SVG attribute of $attributes it refuses', ({ attributes, name, reason }) => {
        const { message } = Result.getOrThrow(Result.flip(Schema.decodeResult(Stroke.Attributes)(attributes)));
        assert.include(message, name);
        assert.include(message, reason);
    });

    it('refuses to write a profile as SVG attributes, which hold one width', () => {
        assert.include(Result.getOrThrow(Result.flip(Schema.encodeResult(Stroke.Attributes)(TAPERED))).message, 'no variable width');
    });
});
