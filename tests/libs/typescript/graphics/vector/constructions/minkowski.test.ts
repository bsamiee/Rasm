import { assert, describe, it } from '@effect/vitest';
import { minkowski } from '@rasm/vector/constructions/minkowski';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Region } from '@rasm/vector/region';
import { Option } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const rectangle = (x: number, y: number, width: number, height: number) => Path.fromShape({ _tag: 'Rect', x, y, width, height });

// --- [TESTS] ---------------------------------------------------------------------------

describe(minkowski, () => {
    it.each([
        { operation: 'sum', bounds: Box.make({ x: 5, y: 7, width: 14, height: 16 }) },
        { operation: 'difference', bounds: Box.make({ x: -9, y: -13, width: 14, height: 16 }) },
    ] as const)('fills the $operation of two rectangles', ({ operation, bounds }) => {
        const swept = minkowski(Region.of(rectangle(0, 0, 10, 10)), Region.of(rectangle(5, 7, 4, 6)), { tolerance: Path.Tolerance.make(1e-2), operation });
        assert.deepStrictEqual(swept.bounds(), Option.some(bounds));
        assert.closeTo(swept.area(), 14 * 16, 1e-2);
    });

    it('narrows a hole by the pattern swept along its edge', () => {
        const framed = Region.of(Path.concat(rectangle(0, 0, 40, 40), rectangle(10, 10, 20, 20)), 'evenodd');
        assert.closeTo(minkowski(framed, Region.of(rectangle(0, 0, 4, 6)), { tolerance: Path.Tolerance.make(1e-2) }).area(), 44 * 46 - 16 * 14, 1e-2);
    });
});
