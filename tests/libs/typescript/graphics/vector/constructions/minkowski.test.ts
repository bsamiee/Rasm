import { assert, describe, it } from '@effect/vitest';
import { minkowski } from '@rasm/vector/constructions/minkowski';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Region } from '@rasm/vector/region';
import { Option, Result } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const rectangle = (x: number, y: number, width: number, height: number) => Path.fromShape({ _tag: 'Rect', x, y, width, height });

// --- [TESTS] ---------------------------------------------------------------------------

describe(minkowski, () => {
    it.each([
        { operation: 'sum', bounds: Box.make({ x: 5, y: 7, width: 14, height: 16 }) },
        { operation: 'difference', bounds: Box.make({ x: -9, y: -13, width: 14, height: 16 }) },
    ] as const)('fills the $operation of two rectangles', ({ operation, bounds }) => {
        const result = minkowski(Region.of(rectangle(0, 0, 10, 10)), Region.of(rectangle(5, 7, 4, 6)), { tolerance: 1e-2, operation }).pipe(Result.getOrThrow);
        assert.deepStrictEqual(result.bounds(), Option.some(bounds));
        assert.closeTo(result.area(), 14 * 16, 1e-2);
    });

    it('refuses a tolerance it would never reach', () => {
        assert.strictEqual(minkowski(rectangle(0, 0, 1, 1), Region.of(rectangle(0, 0, 1, 1)), { tolerance: 0 }).pipe(Result.flip, Result.getOrThrow).reason._tag, 'InvalidArgument');
    });

    it('narrows a hole by the pattern swept along its edge', () => {
        const frame = Region.of(Path.concat(rectangle(0, 0, 40, 40), rectangle(10, 10, 20, 20)), 'evenodd');
        assert.closeTo(Result.getOrThrow(minkowski(frame, Region.of(rectangle(0, 0, 4, 6)), { tolerance: 1e-2 })).area(), 44 * 46 - 16 * 14, 1e-2);
    });

    it.each([
        { subject: 'an open line, its last corner left unjoined to its first', path: Path.fromPolygons([[Point.zero, Point.of(10, 0), Point.of(10, 10)]], { closed: false }), area: 12 * 2 + 2 * 10 },
        { subject: 'a closed line, its inside left empty', path: rectangle(0, 0, 20, 20), area: 22 ** 2 - 18 ** 2 },
    ])('sweeps a square along $subject', ({ path, area }) => {
        assert.closeTo(Result.getOrThrow(minkowski(path, Region.of(rectangle(0, 0, 2, 2)), { tolerance: 1e-2 })).area(), area, 1e-6);
    });
});
