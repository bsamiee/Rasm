import { Effect, Option, Schema } from 'effect';
import { Palette } from '#/rendering/palette';
import type { Master } from '#/source/master';

// --- [TYPES] ---------------------------------------------------------------------------

type Frame = typeof FrameUnion.Type;

// --- [MODELS] --------------------------------------------------------------------------

const PositiveInt = Schema.Int.check(Schema.isGreaterThan(0));
const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const FrameUnion = Schema.Union([
    Schema.TaggedStruct('Intrinsic', {}),
    Schema.TaggedStruct('PixelGrid', {
        width: PositiveInt,
        background: Schema.optionalKey(Palette.Color),
    }),
    Schema.TaggedStruct('OpticalPad', {
        width: PositiveInt,
        padding: NonNegative,
        background: Schema.optionalKey(Palette.Color),
    }).check(Schema.makeFilter(({ width, padding }) => 2 * padding < width || `padding ${padding} leaves no inner width inside ${width}`)),
    Schema.TaggedStruct('Contain', {
        width: PositiveInt,
        height: PositiveInt,
        padding: NonNegative.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0)), Schema.withConstructorDefault(Effect.succeed(0))),
        background: Schema.optionalKey(Palette.Color),
    }).check(Schema.makeFilter(({ width, height, padding }) => 2 * padding < Math.min(width, height) || `padding ${padding} leaves no inner area inside ${width}x${height}`)),
]).pipe(Schema.toTaggedUnion('_tag'));

const Frame = Object.assign(FrameUnion, {
    selectWidth: FrameUnion.match({
        Intrinsic: () => Option.none<number>(),
        PixelGrid: ({ width }) => Option.some(width),
        OpticalPad: ({ width, padding }) => Option.some(width - 2 * padding),
        Contain: ({ width, height, padding }) => Option.some(Math.min(width, height) - 2 * padding),
    }),
    viewport: (frame: Frame, canvas: Master['viewBox'] | Master['size'], inkBounds?: { readonly x: number; readonly y: number; readonly width: number; readonly height: number }) => {
        const originX = 'x' in canvas ? canvas.x : 0;
        const originY = 'y' in canvas ? canvas.y : 0;
        const background = frame._tag === 'Intrinsic' ? Option.none<Palette['color']>() : Option.fromUndefinedOr(frame.background);
        const geometry = FrameUnion.match(frame, {
            Intrinsic: () => ({
                viewBox: { x: originX, y: originY, width: canvas.width, height: canvas.height },
                size: { width: canvas.width, height: canvas.height },
            }),
            PixelGrid: ({ width }) => {
                const maxSide = Math.max(canvas.width, canvas.height);
                if (width >= maxSide) {
                    const side = width / Math.floor(width / maxSide);
                    return {
                        viewBox: { x: originX + (canvas.width - side) / 2, y: originY + (canvas.height - side) / 2, width: side, height: side },
                        size: { width, height: width },
                    };
                }
                const scale = width / maxSide;
                return {
                    viewBox: { x: originX, y: originY, width: canvas.width, height: canvas.height },
                    size: { width: canvas.width * scale, height: canvas.height * scale },
                };
            },
            OpticalPad: ({ width, padding }) => {
                const bounds = inkBounds !== undefined && inkBounds.width >= 0 && inkBounds.height >= 0 && Math.max(inkBounds.width, inkBounds.height) > 0 ? inkBounds : { x: originX, y: originY, width: canvas.width, height: canvas.height };
                const side = (Math.max(bounds.width, bounds.height) * width) / (width - 2 * padding);
                return {
                    viewBox: { x: bounds.x + (bounds.width - side) / 2, y: bounds.y + (bounds.height - side) / 2, width: side, height: side },
                    size: { width, height: width },
                };
            },
            Contain: ({ width, height, padding }) => {
                const scale = Math.min((width - 2 * padding) / canvas.width, (height - 2 * padding) / canvas.height);
                const viewWidth = width / scale;
                const viewHeight = height / scale;
                return {
                    viewBox: { x: originX + (canvas.width - viewWidth) / 2, y: originY + (canvas.height - viewHeight) / 2, width: viewWidth, height: viewHeight },
                    size: { width, height },
                };
            },
        });
        return { ...geometry, background };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Frame };
