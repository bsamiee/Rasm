import { assert, describe, it } from '@effect/vitest';
import { Frame } from '@rasm/iconography/rendering/frame';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Option, Result, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const Side = Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 512 }));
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
        { drawing: 'one box of a drawing', frame: Frame.cases.Region.make({ width: 64, box: Box.make({ x: 4, y: 6, width: 8, height: 4 }) }), canvas: SQUARE, ink: INK, artwork: Number.POSITIVE_INFINITY, placed: { viewBox: Box.make({ x: 4, y: 6, width: 8, height: 4 }), size: { width: 64, height: 32 } } },
        { drawing: 'ink inside a centered circle', frame: Frame.cases.Inscribed.make({ width: 96, radius: 3 / 8 }), canvas: SQUARE, ink: INK, artwork: 72, placed: { viewBox: Box.make({ x: 0, y: -4, width: 24, height: 24 }), size: { width: 96, height: 96 } } },
    ])('frames $drawing', ({ frame, canvas, ink, artwork, placed }) => {
        const layout = Frame.layout(frame);
        assert.deepStrictEqual([layout.artwork, layout.place(canvas, () => Result.succeed(ink))], [artwork, Result.succeed(placed)]);
    });

    it.prop('fills a square by the longer side of a drawing, and a region without a box by its shape', { width: Side, across: Side, down: Side }, ({ width, across, down }) => {
        const size = { width: across, height: down };
        const canvas = { viewBox: Box.make({ x: 0, y: 0, ...size }), size };
        const placedIn = (frame: Frame) => Result.getOrThrow(Frame.layout(frame).place(canvas, () => Result.succeed(INK)));
        const squared = placedIn(Frame.cases.Square.make({ width }));
        assert.deepStrictEqual(squared.size, { width, height: width });
        assert.isTrue(across === down || Math.abs(squared.viewBox.width - Math.max(across, down)) < 1e-9);
        assert.deepStrictEqual(placedIn(Frame.cases.Region.make({ width })), { viewBox: canvas.viewBox, size: { width, height: Math.max(1, Math.round((width * down) / across)) } });
    });
});
