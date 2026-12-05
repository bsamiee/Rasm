import { Effect, Option, Schema } from 'effect';
import type { Master } from '#/master';
import { Palette } from '#/palette';

// --- [MODELS] --------------------------------------------------------------------------

const PositiveInt = Schema.Int.check(Schema.isGreaterThan(0));
const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const Framed = { width: PositiveInt, background: Schema.optionalKey(Palette.Color) };
const FrameUnion = Schema.Union([
    Schema.TaggedStruct('Intrinsic', {}),
    Schema.TaggedStruct('PixelGrid', Framed),
    Schema.TaggedStruct('OpticalPad', { ...Framed, padding: NonNegative }).check(Schema.makeFilter(({ width, padding }) => 2 * padding < width || `padding ${padding} leaves no inner width inside ${width}`)),
    Schema.TaggedStruct('Contain', {
        ...Framed,
        height: PositiveInt,
        padding: NonNegative.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0)), Schema.withConstructorDefault(Effect.succeed(0))),
    }).check(Schema.makeFilter(({ width, height, padding }) => 2 * padding < Math.min(width, height) || `padding ${padding} leaves no inner area inside ${width}x${height}`)),
]).pipe(Schema.toTaggedUnion('_tag'));

const Frame = Object.assign(FrameUnion, {
    targetWidth: FrameUnion.match({
        Intrinsic: () => Option.none(),
        PixelGrid: ({ width }) => Option.some(width),
        OpticalPad: ({ width, padding }) => Option.some(width - 2 * padding),
        Contain: ({ width, height, padding }) => Option.some(Math.min(width, height) - 2 * padding),
    }),
    square: (master: Master, size: number) => (master.size.width === master.size.height ? FrameUnion.cases.PixelGrid.make({ width: size }) : FrameUnion.cases.Contain.make({ width: size, height: size })),
    viewport: (frame: typeof FrameUnion.Type, canvas: Master['viewBox'] | Master['size'], inkBounds?: Master['viewBox']) => {
        const box: Master['viewBox'] = { x: 0, y: 0, ...canvas };
        return {
            ...FrameUnion.match(frame, {
                Intrinsic: () => ({ viewBox: box, size: { width: box.width, height: box.height } }),
                PixelGrid: ({ width }) => {
                    const scale = width / Math.max(box.width, box.height);
                    return scale >= 1 ? { viewBox: centeredBox(box, width / Math.floor(scale)), size: { width, height: width } } : { viewBox: box, size: { width: box.width * scale, height: box.height * scale } };
                },
                OpticalPad: ({ width, padding }) => {
                    const bounds = inkBounds !== undefined && Math.min(inkBounds.width, inkBounds.height) >= 0 && Math.max(inkBounds.width, inkBounds.height) > 0 ? inkBounds : box;
                    return { viewBox: centeredBox(bounds, (Math.max(bounds.width, bounds.height) * width) / (width - 2 * padding)), size: { width, height: width } };
                },
                Contain: ({ width, height, padding }) => {
                    const scale = Math.min((width - 2 * padding) / box.width, (height - 2 * padding) / box.height);
                    return { viewBox: centeredBox(box, width / scale, height / scale), size: { width, height } };
                },
            }),
            background: Option.fromUndefinedOr(FrameUnion.isAnyOf(['Intrinsic'])(frame) ? undefined : frame.background),
        };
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
