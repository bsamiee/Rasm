import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Color } from '@rasm/color/color';
import { Frame } from '@rasm/iconography/rendition/frame';
import { Master } from '@rasm/iconography/source/master';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Effect, Layer, Option, Schema } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WHITE = Color.of(Color.gamuts.sRGB.space, [1, 1, 1]);
const EXACT = Frame.Fit.cases.Exact.make({});
const SNAPPED = Frame.Fit.cases.Snapped.make({ minimum: 2 });
const SQUARE = { viewBox: Box.make({ x: 0, y: 0, width: 24, height: 24 }), size: { width: 24, height: 24 } };
const WIDE = { viewBox: Box.make({ x: 0, y: 0, width: 24, height: 12 }), size: { width: 24, height: 12 } };
const INK = Option.some({ bounds: Box.make({ x: 4, y: 4, width: 12, height: 12 }), centroid: Point.of(12, 8), radius: 9 });

// --- [TESTS] ---------------------------------------------------------------------------

describe(Frame, () => {
    it.effect.each([
        { drawing: 'the canvas as it stands', frame: Frame.cases.Intrinsic.make({}), canvas: SQUARE, ink: INK, artwork: Option.none(), viewport: { ...SQUARE, background: Option.none(), placement: Option.none() } },
        {
            drawing: 'whole pixels per unit and the rest as margin',
            frame: Frame.cases.PixelGrid.make({ width: 50, fit: SNAPPED }),
            canvas: SQUARE,
            ink: INK,
            artwork: Option.some(50),
            viewport: { viewBox: Box.make({ x: -0.5, y: -0.5, width: 25, height: 25 }), size: { width: 50, height: 50 }, background: Option.none(), placement: Option.some({ scale: 2, origin: Point.of(-0.5, -0.5), fit: SNAPPED }) },
        },
        {
            drawing: 'a wide canvas scaled down whole',
            frame: Frame.cases.PixelGrid.make({ width: 12 }),
            canvas: WIDE,
            ink: INK,
            artwork: Option.some(12),
            viewport: { viewBox: WIDE.viewBox, size: { width: 12, height: 6 }, background: Option.none(), placement: Option.some({ scale: 0.5, origin: Point.zero, fit: EXACT }) },
        },
        {
            drawing: 'ink balanced on its centroid inside padding',
            frame: Frame.cases.OpticalPad.make({ width: 64, padding: 1 / 4, background: WHITE }),
            canvas: SQUARE,
            ink: INK,
            artwork: Option.some(32),
            viewport: { viewBox: Box.make({ x: -4, y: -8, width: 32, height: 32 }), size: { width: 64, height: 64 }, background: Option.some(WHITE), placement: Option.some({ scale: 2, origin: Point.of(-4, -8), fit: EXACT }) },
        },
        {
            drawing: 'a canvas without ink balanced on its center',
            frame: Frame.cases.OpticalPad.make({ width: 64, padding: 1 / 8 }),
            canvas: SQUARE,
            ink: Option.none(),
            artwork: Option.some(48),
            viewport: { viewBox: Box.make({ x: -4, y: -4, width: 32, height: 32 }), size: { width: 64, height: 64 }, background: Option.none(), placement: Option.some({ scale: 2, origin: Point.of(-4, -4), fit: EXACT }) },
        },
        {
            drawing: 'a canvas centered in a wide box',
            frame: Frame.cases.Contain.make({ width: 64, height: 32, padding: 1 / 8 }),
            canvas: SQUARE,
            ink: INK,
            artwork: Option.some(24),
            viewport: { viewBox: Box.make({ x: -20, y: -4, width: 64, height: 32 }), size: { width: 64, height: 32 }, background: Option.none(), placement: Option.some({ scale: 1, origin: Point.of(-20, -4), fit: EXACT }) },
        },
        {
            drawing: 'ink inside a centered circle',
            frame: Frame.cases.Inscribed.make({ width: 96, radius: 3 / 8, background: WHITE }),
            canvas: SQUARE,
            ink: INK,
            artwork: Option.some(72),
            viewport: { viewBox: Box.make({ x: 0, y: -4, width: 24, height: 24 }), size: { width: 96, height: 96 }, background: Option.some(WHITE), placement: Option.some({ scale: 4, origin: Point.of(0, -4), fit: EXACT }) },
        },
    ])(
        'frames $drawing',
        Effect.fnUntraced(function* ({ frame, canvas, ink, artwork, viewport }) {
            assert.deepStrictEqual(Frame.targetWidth(frame), artwork);
            assert.deepStrictEqual(yield* Frame.viewport(frame, canvas, Effect.succeed(ink)), viewport);
        }),
    );

    it.effect.each([
        { master: 'square', viewBox: '0 0 24 24', frame: Frame.cases.PixelGrid.make({ width: 32 }) },
        { master: 'wide', viewBox: '0 0 32 16', frame: Frame.cases.Contain.make({ width: 32, height: 32 }) },
    ])(
        'fills a square with a $master master by $frame._tag',
        Effect.fnUntraced(
            function* ({ viewBox, frame }) {
                assert.deepStrictEqual(Frame.square(yield* Master.parse(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="${viewBox}"/>`), 32), frame);
            },
            Effect.provide(Layer.merge(layer, Digest.layerWebCrypto)),
        ),
    );

    it.each([
        { bound: 'no padding', frame: { _tag: 'OpticalPad', width: 32, padding: 0 } },
        { bound: 'a circle as wide as the frame', frame: { _tag: 'Inscribed', width: 32, radius: 0.5 } },
    ] as const)('spends the whole width on artwork with $bound', ({ frame }) => {
        assert.deepStrictEqual(Frame.targetWidth(Schema.decodeSync(Frame)(frame)), Option.some(32));
    });

    it.effect.each([
        { fault: 'padding that leaves no artwork', frame: { _tag: 'OpticalPad', width: 32, padding: 0.5 } },
        { fault: 'negative padding', frame: { _tag: 'Contain', width: 32, height: 32, padding: -0.01 } },
        { fault: 'a circle without area', frame: { _tag: 'Inscribed', width: 32, radius: 0 } },
        { fault: 'a circle wider than the frame', frame: { _tag: 'Inscribed', width: 32, radius: 0.51 } },
        { fault: 'a frame without pixels', frame: { _tag: 'PixelGrid', width: 0 } },
    ])(
        'refuses $fault',
        Effect.fnUntraced(function* ({ frame }) {
            assertInstanceOf(yield* Effect.flip(Schema.decodeUnknownEffect(Frame)(frame)), Schema.SchemaError);
        }),
    );
});
