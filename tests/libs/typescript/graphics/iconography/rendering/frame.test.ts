import { assert, describe, it } from '@effect/vitest';
import { Frame } from '@rasm/iconography/rendering/frame';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Option, Result, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const SQUARE = { viewBox: Box.make({ x: 0, y: 0, width: 24, height: 24 }), size: { width: 24, height: 24 } };
const WIDE = { viewBox: Box.make({ x: 0, y: 0, width: 24, height: 12 }), size: { width: 24, height: 12 } };
const INK = Option.some({ bounds: Box.make({ x: 4, y: 4, width: 12, height: 12 }), centroid: Point.of(12, 8), radius: 9 });

// --- [TESTS] ---------------------------------------------------------------------------

describe('Frame', () => {
    it.each([
        { drawing: 'the canvas as it stands', frame: Frame.cases.Intrinsic.make({}), canvas: SQUARE, ink: INK, artwork: Infinity, placed: SQUARE },
        { drawing: 'whole pixels per unit and the rest as margin', frame: Frame.cases.PixelGrid.make({ width: 50 }), canvas: SQUARE, ink: INK, artwork: 50, placed: { viewBox: Box.make({ x: -0.5, y: -0.5, width: 25, height: 25 }), size: { width: 50, height: 50 } } },
        { drawing: 'a wide canvas scaled down whole into a square', frame: Frame.cases.PixelGrid.make({ width: 12 }), canvas: WIDE, ink: INK, artwork: 12, placed: { viewBox: Box.make({ x: 0, y: -6, width: 24, height: 24 }), size: { width: 12, height: 12 } } },
        { drawing: 'ink balanced on its centroid inside padding', frame: Frame.cases.OpticalPad.make({ width: 64, padding: 1 / 4 }), canvas: SQUARE, ink: INK, artwork: 32, placed: { viewBox: Box.make({ x: -4, y: -8, width: 32, height: 32 }), size: { width: 64, height: 64 } } },
        { drawing: 'a canvas without ink balanced on its center', frame: Frame.cases.OpticalPad.make({ width: 64, padding: 1 / 8 }), canvas: SQUARE, ink: Option.none(), artwork: 48, placed: { viewBox: Box.make({ x: -4, y: -4, width: 32, height: 32 }), size: { width: 64, height: 64 } } },
        { drawing: 'a canvas centered in a wide box', frame: Frame.cases.Contain.make({ width: 64, height: 32, padding: 1 / 8 }), canvas: SQUARE, ink: INK, artwork: 24, placed: { viewBox: Box.make({ x: -20, y: -4, width: 64, height: 32 }), size: { width: 64, height: 32 } } },
        { drawing: 'ink inside a centered circle', frame: Frame.cases.Inscribed.make({ width: 96, radius: 3 / 8 }), canvas: SQUARE, ink: INK, artwork: 72, placed: { viewBox: Box.make({ x: 0, y: -4, width: 24, height: 24 }), size: { width: 96, height: 96 } } },
    ])('frames $drawing', ({ frame, canvas, ink, artwork, placed }) => {
        const layout = Frame.layout(frame);
        assert.deepStrictEqual([layout.artwork, layout.place(canvas, () => Result.succeed(ink))], [artwork, Result.succeed(placed)]);
    });

    it.each([
        { bound: 'padding that leaves no artwork', refused: { _tag: 'OpticalPad', width: 32, padding: 0.5 }, accepted: { _tag: 'OpticalPad', width: 32, padding: 0.49 } },
        { bound: 'a circle wider than the frame', refused: { _tag: 'Inscribed', width: 32, radius: 0.51 }, accepted: { _tag: 'Inscribed', width: 32, radius: 0.5 } },
    ])('refuses $bound', ({ refused, accepted }) => {
        assert.deepStrictEqual(
            [refused, accepted].map((frame) => Result.isSuccess(Schema.decodeUnknownResult(Frame)(frame))),
            [false, true],
        );
    });
});
