import { Color } from '@rasm/color/color';
import { Box } from '@rasm/vector/box';
import { Effect, Option, Schema } from 'effect';
import type { Master } from '#/master';

// --- [MODELS] --------------------------------------------------------------------------

const isBox = Schema.is(Box);
const PositiveInt = Schema.Int.check(Schema.isGreaterThan(0));
const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const Framed = { width: PositiveInt, background: Schema.optionalKey(Color.FromInput) };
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

type Frame = typeof FrameUnion.Type;

// --- [OPERATIONS] ----------------------------------------------------------------------

const targetWidth = (frame: Frame): Option.Option<number> =>
    FrameUnion.match(frame, {
        Intrinsic: () => Option.none(),
        PixelGrid: ({ width }) => Option.some(width),
        OpticalPad: ({ width, padding }) => Option.some(width - 2 * padding),
        Contain: ({ width, height, padding }) => Option.some(Math.min(width, height) - 2 * padding),
    });

const square = (master: Master, size: number): Frame => (master.size.width === master.size.height ? FrameUnion.cases.PixelGrid.make({ width: size }) : FrameUnion.cases.Contain.make({ width: size, height: size }));

const viewport = (frame: Frame, canvas: Box | typeof Box.Size.Type, inkBounds: Option.Option<Box> = Option.none()): { readonly viewBox: Box; readonly size: typeof Box.Size.Type; readonly background: Option.Option<Color> } => {
    const box = isBox(canvas) ? canvas : Box.of(0, 0, canvas.width, canvas.height);
    const geometry = FrameUnion.match(frame, {
        Intrinsic: () => ({ viewBox: box, size: box.size }),
        PixelGrid: ({ width }) => {
            const scale = width / Math.max(box.width, box.height);
            return scale >= 1 ? { viewBox: Box.centered(box, width / Math.floor(scale)), size: { width, height: width } } : { viewBox: box, size: { width: box.width * scale, height: box.height * scale } };
        },
        OpticalPad: ({ width, padding }) => {
            const bounds = inkBounds.pipe(
                Option.filter((rect) => Math.max(rect.width, rect.height) > 0),
                Option.getOrElse(() => box),
            );
            return { viewBox: Box.centered(bounds, (Math.max(bounds.width, bounds.height) * width) / (width - 2 * padding)), size: { width, height: width } };
        },
        Contain: ({ width, height, padding }) => {
            const scale = Math.min((width - 2 * padding) / box.width, (height - 2 * padding) / box.height);
            return { viewBox: Box.centered(box, width / scale, height / scale), size: { width, height } };
        },
    });
    return {
        ...geometry,
        background: frame._tag === 'Intrinsic' ? Option.none() : Option.fromUndefinedOr(frame.background),
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Frame: typeof FrameUnion & {
    readonly targetWidth: typeof targetWidth;
    readonly square: typeof square;
    readonly viewport: typeof viewport;
} = Object.assign(FrameUnion, {
    targetWidth,
    square,
    viewport,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Frame };
