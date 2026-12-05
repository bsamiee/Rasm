import { Effect, Option, Schema } from 'effect';
import type { Master } from '#/master';
import { Palette } from '#/palette';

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
    targetWidth: FrameUnion.match({
        Intrinsic: () => Option.none<number>(),
        PixelGrid: ({ width }) => Option.some(width),
        OpticalPad: ({ width, padding }) => Option.some(width - 2 * padding),
        Contain: ({ width, height, padding }) => Option.some(Math.min(width, height) - 2 * padding),
    }),
    square: (master: Master, size: number) => (master.size.width === master.size.height ? FrameUnion.cases.PixelGrid.make({ width: size }) : FrameUnion.cases.Contain.make({ width: size, height: size })),
    viewport: (frame: typeof FrameUnion.Type, canvas: Master['viewBox'] | Master['size'], inkBounds?: Master['viewBox']) => {
        const box = { x: 'x' in canvas ? canvas.x : 0, y: 'y' in canvas ? canvas.y : 0, width: canvas.width, height: canvas.height };
        const background = FrameUnion.guards.Intrinsic(frame) ? Option.none<Palette['color']>() : Option.fromUndefinedOr(frame.background);
        const geometry = FrameUnion.match(frame, {
            Intrinsic: () => ({ viewBox: box, size: { width: box.width, height: box.height } }),
            PixelGrid: ({ width }) => {
                const maxSide = Math.max(box.width, box.height);
                if (width >= maxSide) {
                    const side = width / Math.floor(width / maxSide);
                    return { viewBox: centeredBox(box, side), size: { width, height: width } };
                }
                const scale = width / maxSide;
                return { viewBox: box, size: { width: box.width * scale, height: box.height * scale } };
            },
            OpticalPad: ({ width, padding }) => {
                const bounds = inkBounds !== undefined && inkBounds.width >= 0 && inkBounds.height >= 0 && Math.max(inkBounds.width, inkBounds.height) > 0 ? inkBounds : box;
                const side = (Math.max(bounds.width, bounds.height) * width) / (width - 2 * padding);
                return { viewBox: centeredBox(bounds, side), size: { width, height: width } };
            },
            Contain: ({ width, height, padding }) => {
                const scale = Math.min((width - 2 * padding) / box.width, (height - 2 * padding) / box.height);
                return { viewBox: centeredBox(box, width / scale, height / scale), size: { width, height } };
            },
        });
        return { ...geometry, background };
    },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const centeredBox = (box: Master['viewBox'], width: number, height = width) => ({
    x: box.x + (box.width - width) / 2,
    y: box.y + (box.height - height) / 2,
    width,
    height,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Frame };
