import { assert, describe, it } from '@effect/vitest';
import { Stroke } from '@rasm/vector/painting/stroke';
import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { Array, Number, Option, Result, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const LINE = Path.fromShape({ _tag: 'Line', x1: 0, y1: 0, x2: 20, y2: 0 });
const TAPERED = Stroke.make({
    width: 4,
    profile: Stroke.Profile.cases.Variable.make({
        stops: [
            { at: 0, width: 0.25, smooth: true },
            { at: 1, width: 1, smooth: true },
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

    it('fits a whole number of dashes to each side, half a dash on either side of a corner', () => {
        const stroke = Stroke.make({ pattern: Stroke.Dash.cases.Dashed.make({ array: [6, 4], offset: 1, alignment: 'corners' }) });
        assert.deepStrictEqual(stroke.dash(Path.fromPolygons([[Point.zero, Point.of(20, 0), Point.of(20, 10)]], false)).toPolygons(), [
            [Point.zero, Point.of(3, 0)],
            [Point.of(7, 0), Point.of(13, 0)],
            [Point.of(17, 0), Point.of(20, 0), Point.of(20, 3)],
            [Point.of(20, 7), Point.of(20, 10)],
        ]);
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

    it.each([{ 'stroke-width': '10%' }, { 'stroke-miterlimit': '0.5' }, { 'stroke-dasharray': '4, -1' }] as const)('refuses the SVG attribute %o', (attributes) => {
        assert.isTrue(Result.isFailure(Schema.decodeResult(Stroke.Attributes)(attributes)));
    });

    it('refuses to write a profile as SVG attributes, which hold one width', () => {
        assert.isTrue(Result.isFailure(Schema.encodeResult(Stroke.Attributes)(TAPERED)));
    });
});
