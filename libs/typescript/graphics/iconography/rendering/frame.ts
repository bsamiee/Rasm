import { Color } from '@rasm/color/color';
import { Box } from '@rasm/vector/primitives/box';
import { Effect, Option, Result, Schema } from 'effect';
import type { Ink } from '#/rendering/ink';
import { PixelFit } from '#/rendering/pixel-fit';
import type { Master } from '#/source/master';

// --- [TYPES] ---------------------------------------------------------------------------

type Canvas = ReturnType<Master['canvas']>;
type Layout = { readonly artwork: number; readonly place: <E>(canvas: Canvas, ink: () => Result.Result<Option.Option<typeof Ink.Metrics.Type>, E>) => Result.Result<Canvas, E> };

const Padding = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0), Schema.isLessThan(1 / 2)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(0)), Schema.withConstructorDefault(Effect.succeed(0)));
const Pixels = Schema.Int.check(Schema.isGreaterThan(0));
const Surface = { background: Schema.optionalKey(Color.Input), snap: Schema.optionalKey(Schema.Struct({ minimumStemWidth: PixelFit.fields.minimumStemWidth })) };
const Sized = { ...Surface, width: Pixels };

const Frames = Schema.TaggedUnion({
    Intrinsic: Surface,
    PixelGrid: Sized,
    Square: Sized,
    OpticalPad: { ...Sized, padding: Padding },
    Contain: { ...Sized, height: Pixels, padding: Padding },
    Region: { ...Sized, box: Schema.optionalKey(Box.NonEmpty) },
    Inscribed: { ...Sized, radius: Schema.Finite.check(Schema.isGreaterThan(0), Schema.isLessThanOrEqualTo(1 / 2)) },
});

type Frame = typeof Frames.Type;

const Frame = Object.assign(Frames, {
    layout: (frame: Frame): Layout =>
        Frames.match(frame, {
            Intrinsic: () => ({ artwork: Number.POSITIVE_INFINITY, place: (canvas: Canvas) => Result.succeed(canvas) }),
            PixelGrid: fitSquare,
            Square: fitSquare,
            OpticalPad: ({ width, padding }) => centerOnCentroid(width, 1 / 2 - padding, ({ bounds, centroid }) => Math.max(centroid.x - bounds.minX, bounds.maxX - centroid.x, centroid.y - bounds.minY, bounds.maxY - centroid.y)),
            Inscribed: ({ width, radius }) => centerOnCentroid(width, radius, (metrics) => metrics.radius),
            Contain: ({ width, height, padding }) => {
                const inset = 2 * padding * Math.min(width, height);
                return {
                    artwork: Math.min(width, height) - inset,
                    place: ({ viewBox }: Canvas) => {
                        const scale = Math.min((width - inset) / viewBox.width, (height - inset) / viewBox.height);
                        return Result.succeed({ viewBox: viewBox.resize(width / scale, height / scale), size: { width, height } });
                    },
                };
            },
            Region: ({ width, box }) => ({
                artwork: box === undefined ? width : Number.POSITIVE_INFINITY,
                place: ({ viewBox: whole }: Canvas) => {
                    const viewBox = box ?? whole;
                    return Result.succeed({ viewBox, size: { width, height: Math.max(1, Math.round((width * viewBox.height) / viewBox.width)) } });
                },
            }),
        }),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const fitSquare = (frame: typeof Frames.cases.PixelGrid.Type | typeof Frames.cases.Square.Type): Layout => ({
    artwork: frame.width,
    place: ({ viewBox, size }) => {
        const { width } = frame;
        const magnification = width / Math.max(size.width, size.height);
        const side = Frames.guards.Square(frame) && size.width !== size.height ? Math.max(viewBox.width, viewBox.height) : (width * viewBox.width) / (size.width * (magnification < 1 ? magnification : Math.floor(magnification)));
        return Result.succeed({ viewBox: viewBox.resize(side), size: { width, height: width } });
    },
});

const centerOnCentroid = (width: number, radius: number, reach: (metrics: typeof Ink.Metrics.Type) => number): Layout => ({
    artwork: 2 * radius * width,
    place: ({ viewBox }, ink) =>
        Result.map(ink(), (inkMetrics) => {
            const metrics = Option.getOrElse(inkMetrics, () => ({ bounds: viewBox, centroid: viewBox.center, radius: Math.hypot(viewBox.width, viewBox.height) / 2 }));
            return { viewBox: Box.around(metrics.centroid, reach(metrics) / radius), size: { width, height: width } };
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Frame };
