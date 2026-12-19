import { assert, describe, it } from '@effect/vitest';
import { Ink } from '@rasm/iconography/rendition/ink';
import { PixelFit } from '@rasm/iconography/rendition/pixel-fit';
import { Stroke } from '@rasm/vector/painting/stroke';
import { Path } from '@rasm/vector/path';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Region } from '@rasm/vector/region';
import { Option, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CANVAS = Box.make({ x: 0, y: 0, width: 24, height: 24 });
const CURRENT = Ink.Paint.cases.Current.make({});
const UNIT = PixelFit.make({ scale: 1, origin: Point.zero, minimum: 1 });
const OFFSET = PixelFit.make({ scale: 2, origin: Point.of(0.25, 0.25), minimum: 2 });

// --- [OPERATIONS] ----------------------------------------------------------------------

const stroked = (d: string, stroke: Parameters<typeof Stroke.make>[0]) => Ink.Layer.cases.Stroke.make({ path: Schema.decodeSync(Path.Svg)(d), stroke: Stroke.make(stroke), paint: CURRENT, opacity: 1 });
const filled = (d: string) => Ink.Layer.cases.Fill.make({ region: Region.of(Schema.decodeSync(Path.Svg)(d)), paint: CURRENT, opacity: 1 });

// --- [TESTS] ---------------------------------------------------------------------------

describe(PixelFit, () => {
    it.each([
        { drawing: 'a square on the grid', layers: [filled('M4 4H20V20H4Z')], crispness: { edges: 0, stems: 0, aligned: 1 } },
        { drawing: 'nothing', layers: [], crispness: { edges: 0, stems: 0, aligned: 1 } },
        { drawing: 'a rectangle off the grid', layers: [filled('M4.25 4.5H7.75V6.5H4.25Z')], crispness: { edges: (2 * 2 * 0.25 + 2 * 3.5 * 0.5) / (2 * 2 + 2 * 3.5), stems: (0.5 + 0) / 2, aligned: 0 } },
    ])('measures $drawing by the length of its edges and its stems', ({ layers, crispness }) => {
        assert.deepStrictEqual(UNIT.crispness(Ink.make({ canvas: CANVAS, layers })), crispness);
    });

    it.each([
        { drawing: 'an odd stroke centers on a pixel', fit: UNIT, layer: stroked('M4.3 6.2H19.7', { width: 1.4 }), edges: [4, 6, 20, 7] },
        { drawing: 'an even stroke centers between pixels', fit: UNIT, layer: stroked('M4.3 10.3H19.7', { width: 2.2 }), edges: [4, 9, 20, 11] },
        { drawing: 'round caps end on pixel edges', fit: UNIT, layer: stroked('M4.3 6.2H19.7', { width: 1.4, cap: 'round' }), edges: [4, 6, 20, 7] },
        { drawing: 'a filled stem rounds its width', fit: UNIT, layer: filled('M4.35 14.4H18.65V17.8H4.35Z'), edges: [5, 15, 19, 18] },
        { drawing: 'a hairline thickens to the minimum of a scaled, offset grid', fit: OFFSET, layer: stroked('M4.1 8.1H20.1', { width: 0.3 }), edges: [4.25, 7.75, 20.25, 8.75] },
    ])('fits pixels so that $drawing', ({ fit, layer, edges }) => {
        const fitted = fit.apply(Ink.make({ canvas: CANVAS, layers: [layer] }));
        const { minX, minY, maxX, maxY } = Option.getOrThrow(fitted.outline().bounds());
        assert.deepStrictEqual(
            [minX, minY, maxX, maxY].map((edge) => Number(edge.toFixed(9))),
            edges,
        );
        assert.deepStrictEqual(fit.apply(fitted), fitted);
        assert.deepStrictEqual(fit.crispness(fitted), { edges: 0, stems: 0, aligned: 1 });
    });
});
