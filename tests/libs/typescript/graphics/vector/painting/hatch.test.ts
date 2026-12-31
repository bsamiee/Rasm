import { assert, describe, it } from '@effect/vitest';
import { Hatch } from '@rasm/vector/painting/hatch';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { PathMeasure } from '@rasm/vector/queries/path-measure';
import { Region } from '@rasm/vector/region';
import { Array, Result, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Length = Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 4 }));
const Spacing = Schema.Literals([-2, -1, 1, 2]);
const Whole = Schema.Int.check(Schema.isBetween({ minimum: -30, maximum: 30 }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const phase = (position: number, period: number) => {
    const rest = ((position % period) + period) % period;
    return period - rest < 1e-6 ? 0 : rest;
};

// --- [FIXTURES] ------------------------------------------------------------------------

const FIELD = Region.of(Path.fromBox(Box.make({ x: -20, y: -15, width: 40, height: 30 })));
const PATTERNS = { ANSI31: Hatch.make({ description: 'Iron and brick', families: [{ angle: Math.PI / 4, origin: Point.of(1, 2), offset: Point.of(-0.25, 0.5), dashes: [2, -1, 0] }] }) };

// --- [TESTS] ---------------------------------------------------------------------------

describe(Hatch, () => {
    it('reads a PAT pattern past comments, its angle in degrees', () => {
        const wire = '*ANSI31, Iron and brick\n45, 1,2, -.25,.5, 2,-1,0\n';
        assert.deepStrictEqual(Schema.decodeSync(Hatch.Pat)(`; comment\n${wire}`), PATTERNS);
        assert.strictEqual(Schema.encodeSync(Hatch.Pat)(PATTERNS), wire);
    });

    it.each([
        { fault: 'lines before any name', text: '0, 0,0, 0,1\n', reason: '*NAME header before family lines' },
        { fault: 'lines stacked on the first', text: '*ZERO\n0, 0,0, 0,0\n', reason: '["ZERO"]["families"][0]' },
        { fault: 'dashes of no length', text: '*GOOD\n0, 0,0, 0,1\n*BAD\n0, 0,0, 0,1\n0, 0,0, 0,1, 0,0\n', reason: '["BAD"]["families"][1]' },
    ])('says where a PAT pattern has $fault', ({ text, reason }) => {
        assert.include(Result.getOrThrow(Result.flip(Schema.decodeResult(Hatch.Pat)(text))).message, reason);
    });

    it.prop(
        'draws the dashes of each line that crosses a rectangle, at any slant',
        { angle: Whole, x: Whole, y: Whole, shift: Whole, spacing: Spacing, dash: Length, gap: Length },
        ({ angle, x, y, shift, spacing, dash, gap }) => {
            const direction = Point.polar(angle / 10, 1);
            const origin = Point.of(x, y);
            const normal = Point.perpendicular(direction);
            const runs = Hatch.make({ families: [{ angle: angle / 10, origin, offset: Point.of(shift, spacing), dashes: [dash, -gap] }] }).fill(FIELD);
            const coordinates = runs.toPolygons().map((run) => run.map((point) => ({ position: Point.dot(Point.subtract(point, origin), direction), line: Point.dot(Point.subtract(point, origin), normal) / spacing })));
            assert.deepStrictEqual(
                coordinates.flat().filter(({ line, position }) => Math.abs(line - Math.round(line)) > 1e-6 || phase(position - Math.round(line) * shift, dash + gap) > dash + 1e-6),
                [],
            );
            const coveredArea = PathMeasure.of(runs).length * Math.abs(spacing) * ((dash + gap) / dash);
            assert.closeTo(coveredArea, 40 * 30, (2 * (40 + 30) * (Math.abs(spacing) + dash + gap)) / 2);
        },
        { arbitrary: { seed: 42 } },
    );

    it.each([
        { marks: 'dashes from the origin of each line', dashes: [2, -2], origin: Point.of(0, 1), side: 10, runs: Array.cartesianWith([1, 3, 5, 7, 9], [0, 4, 8], (y, x) => [Point.of(x, y), Point.of(x + 2, y)]) },
        { marks: 'a dot for each dash of no length', dashes: [0, -2], origin: Point.of(1, 1), side: 4, runs: Array.cartesianWith([1, 3], [1, 3], (y, x) => [Point.of(x, y), Point.of(x, y)]) },
    ])('fills a square with $marks', ({ dashes, origin, side, runs }) => {
        const lines = Hatch.make({ families: [{ angle: 0, origin, offset: Point.of(0, 2), dashes }] }).fill(Region.of(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: side, height: side })));
        assert.sameDeepMembers(
            lines.toPolygons().map((line) => line.toSorted((a, b) => a.x - b.x)),
            runs,
        );
    });

    it('draws nothing in an empty region', () => {
        const hatch = Hatch.make({ families: [{ angle: 0, origin: Point.zero, offset: Point.of(0, 2), dashes: [] }] });
        assert.isTrue(hatch.fill(Region.empty).isEmpty);
    });
});
