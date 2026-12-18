import { assert, describe, it } from '@effect/vitest';
import { Hatch } from '@rasm/vector/painting/hatch';
import { Path } from '@rasm/vector/path';
import { Point } from '@rasm/vector/primitives/point';
import { Region } from '@rasm/vector/region';
import { Array, Result, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PATTERNS = { ANSI31: Hatch.make({ description: 'Iron and brick', families: [{ angle: Math.PI / 4, origin: Point.of(1, 2), offset: Point.of(-0.25, 0.5), dashes: [2, -1, 0] }] }) };

// --- [TESTS] ---------------------------------------------------------------------------

describe(Hatch, () => {
    it('reads a PAT pattern past comments, its angle in degrees', () => {
        assert.deepStrictEqual(Schema.decodeSync(Hatch.Pat)('; comment\n*ANSI31, Iron and brick\n45, 1,2, -.25,.5, 2,-1,0\n'), PATTERNS);
    });

    it('writes a PAT pattern in degrees without leading zeros', () => {
        assert.strictEqual(Schema.encodeSync(Hatch.Pat)(PATTERNS), '*ANSI31, Iron and brick\n45, 1,2, -.25,.5, 2,-1,0\n');
    });

    it.each([
        { fault: 'lines before any name', text: '0, 0,0, 0,1\n' },
        { fault: 'lines stacked on the first', text: '*ZERO\n0, 0,0, 0,0\n' },
        { fault: 'dashes of no length', text: '*BAD\n0, 0,0, 0,1, 0,0\n' },
    ])('refuses a PAT pattern of $fault', ({ text }) => {
        assert.isTrue(Result.isFailure(Schema.decodeResult(Hatch.Pat)(text)));
    });

    it.each([
        { marks: 'dashes from the origin of each line', dashes: [2, -2], origin: Point.of(0, 1), side: 10, drawn: Array.cartesianWith([1, 3, 5, 7, 9], [0, 4, 8], (y, x) => [Point.of(x, y), Point.of(x + 2, y)]) },
        { marks: 'a dot for each dash of no length', dashes: [0, -2], origin: Point.of(1, 1), side: 4, drawn: Array.cartesianWith([1, 3], [1, 3], (y, x) => [Point.of(x, y), Point.of(x, y)]) },
    ])('fills a square with $marks', ({ dashes, origin, side, drawn }) => {
        const lines = Hatch.make({ families: [{ angle: 0, origin, offset: Point.of(0, 2), dashes }] }).fill(Region.of(Path.fromShape({ _tag: 'Rect', x: 0, y: 0, width: side, height: side })));
        assert.sameDeepMembers(
            lines.toPolygons().map((line) => line.toSorted((a, b) => a.x - b.x)),
            drawn,
        );
    });

    it('draws nothing in an empty region', () => {
        const hatch = Hatch.make({ families: [{ angle: 0, origin: Point.zero, offset: Point.of(0, 2), dashes: [] }] });
        assert.isTrue(hatch.fill(Region.empty).isEmpty);
    });
});
