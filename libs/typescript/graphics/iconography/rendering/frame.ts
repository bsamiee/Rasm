import { Color } from '@rasm/color/color';
import { Box } from '@rasm/vector/primitives/box';
import { Effect, Option, Result, Schema } from 'effect';
import type { Ink } from '#/rendering/ink';

// --- [TYPES] ---------------------------------------------------------------------------

type Canvas = { readonly viewBox: Box; readonly size: Box['size'] };
type Layout = { readonly artwork: number; readonly place: <E>(canvas: Canvas, ink: () => Result.Result<Option.Option<typeof Ink.Metrics.Type>, E>) => Result.Result<Canvas, E> };

const Pixels = Schema.Int.check(Schema.isGreaterThan(0));
const Padding = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0), Schema.isLessThan(1 / 2));
const Surface = { background: Schema.optionalKey(Color.Input), snap: Schema.optionalKey(Schema.Struct({ minimum: Pixels.pipe(Schema.withDecodingDefaultKey(Effect.succeed(1)), Schema.withConstructorDefault(Effect.succeed(1))) })) };
const Frames = Schema.TaggedUnion({
    Intrinsic: Surface,
    PixelGrid: { ...Surface, width: Pixels },
    Square: { ...Surface, width: Pixels },
    OpticalPad: { ...Surface, width: Pixels, padding: Padding },
    Contain: { ...Surface, width: Pixels, height: Pixels, padding: Padding.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0)), Schema.withConstructorDefault(Effect.succeed(0))) },
    Region: { ...Surface, width: Pixels, box: Schema.optionalKey(Box.NonEmpty) },
    Inscribed: { ...Surface, width: Pixels, radius: Schema.Finite.check(Schema.isGreaterThan(0), Schema.isLessThanOrEqualTo(1 / 2)) },
});

type Frame = typeof Frames.Type;

const Frame = Object.assign(Frames, {
    layout: (frame: Frame): Layout =>
        Frames.match(frame, {
            Intrinsic: () => ({ artwork: Number.POSITIVE_INFINITY, place: (canvas: Canvas) => Result.succeed(canvas) }),
            PixelGrid: ({ width }) => ({
                artwork: width,
                place: ({ viewBox, size }: Canvas) => {
                    const magnification = width / Math.max(size.width, size.height);
                    return Result.succeed({ viewBox: Box.centered(viewBox, (width * viewBox.width) / (size.width * (magnification < 1 ? magnification : Math.floor(magnification)))), size: square(width) });
                },
            }),
            OpticalPad: ({ width, padding }) => ({ artwork: width * (1 - 2 * padding), place: centerOnCentroid(width, ({ bounds, centroid }) => Math.max(centroid.x - bounds.minX, bounds.maxX - centroid.x, centroid.y - bounds.minY, bounds.maxY - centroid.y) / (1 / 2 - padding)) }),
            Contain: ({ width, height, padding }) => {
                const inset = 2 * padding * Math.min(width, height);
                return {
                    artwork: Math.min(width, height) - inset,
                    place: ({ viewBox }: Canvas) => {
                        const scale = Math.min((width - inset) / viewBox.width, (height - inset) / viewBox.height);
                        return Result.succeed({ viewBox: Box.centered(viewBox, width / scale, height / scale), size: { width, height } });
                    },
                };
            },
            Square: ({ width }) => ({ artwork: width, place: fitSquare(width) }),
            Region: ({ width, box }) => ({
                artwork: box === undefined ? width : Number.POSITIVE_INFINITY,
                place: ({ viewBox: whole }: Canvas) => {
                    const viewBox = box ?? whole;
                    return Result.succeed({ viewBox, size: { width, height: Math.max(1, Math.round((width * viewBox.height) / viewBox.width)) } });
                },
            }),
            Inscribed: ({ width, radius }) => ({ artwork: 2 * radius * width, place: centerOnCentroid(width, (metrics) => metrics.radius / radius) }),
        }),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const fitSquare =
    (width: number): Layout['place'] =>
    (canvas, ink) =>
        Frame.layout(canvas.size.width === canvas.size.height ? Frames.cases.PixelGrid.make({ width }) : Frames.cases.Contain.make({ width, height: width })).place(canvas, ink);

const square = (side: number): Box['size'] => ({ width: side, height: side });

const centerOnCentroid =
    (width: number, sideOf: (metrics: typeof Ink.Metrics.Type) => number): Layout['place'] =>
    ({ viewBox }, ink) =>
        Result.map(ink(), (measured) => {
            const metrics = Option.getOrElse(measured, () => ({ bounds: viewBox, centroid: viewBox.center, radius: Math.hypot(viewBox.width, viewBox.height) / 2 }));
            return { viewBox: Box.centered(Box.make({ ...metrics.centroid, width: 0, height: 0 }), sideOf(metrics)), size: square(width) };
        });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Frame };
