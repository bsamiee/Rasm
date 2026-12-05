import { getArrayCodec, getConstantCodec, getHiddenPrefixCodec, getStructCodec, getU8Codec, getU16Codec, getU32Codec, transformCodec } from '@solana/codecs';
import { Array, Bytes, Effect, Option, Order, Predicate, Record, Schema, String, Struct, pipe } from 'effect';
import { Png } from '#/containers/png';
import { IconographyError } from '#/error';
import { Frame } from '#/frame';
import { Icon } from '#/icon';
import type { Master } from '#/master';
import type { Palette } from '#/palette';
import { Renderer } from '#/renderer';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MAX_DIMENSION = 256;
const MAX_COUNT = 0xff_ff;
const SAMPLES_PER_PIXEL = {
    [Png.colorType.Grayscale]: 1,
    [Png.colorType.Truecolor]: 3,
    [Png.colorType.Indexed]: 1,
    [Png.colorType.GrayscaleAlpha]: 2,
    [Png.colorType.TruecolorAlpha]: 4,
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const isDimension = Schema.is(Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: MAX_DIMENSION })));
const DimensionByte = transformCodec(
    getU8Codec(),
    (dimension: number) => (dimension === MAX_DIMENSION ? 0 : dimension),
    (byte: number) => (byte === 0 ? MAX_DIMENSION : byte),
);
const IcoEntry = getStructCodec([
    ['width', DimensionByte],
    ['height', DimensionByte],
    ['colorCount', getU8Codec()],
    ['reserved', getU8Codec()],
    ['planes', getU16Codec()],
    ['bitCount', getU16Codec()],
    ['size', getU32Codec()],
    ['offset', getU32Codec()],
]);
const IcoDirectory = getHiddenPrefixCodec(getArrayCodec(IcoEntry, { size: getU16Codec(), requireSizePrefix: true }), [getConstantCodec(Uint8Array.fromHex('00000100'))]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const labelOf = (subject?: string, fallback: Option.Option<string> = Option.none()) =>
    Option.fromUndefinedOr(subject?.trim()).pipe(
        Option.filter(String.isNonEmpty),
        Option.orElse(() => fallback),
        Option.getOrElse(() => 'ico'),
    );

const checkDimension = (subject: string, expected?: { readonly index: number; readonly width: number; readonly height: number }) => (width: number, height: number) => {
    if (width > MAX_DIMENSION || height > MAX_DIMENSION) {
        return IconographyError.of({ _tag: 'Unsupported', detail: `ico entry ${width}x${height} outside 1..${MAX_DIMENSION}` }, subject)();
    }
    if (expected !== undefined && (width !== expected.width || height !== expected.height)) {
        return IconographyError.of({ _tag: 'Unreadable', detail: `ico entry ${expected.index} dimension mismatch` }, subject)();
    }
    return Effect.void;
};

const requireUniqueDimensions = (entries: readonly { readonly width: number; readonly height: number }[], subject: string) =>
    pipe(
        entries,
        Array.groupBy(({ width, height }) => `${width}x${height}`),
        Record.findFirst((group) => group.length > 1),
        Option.map(([key]) => IconographyError.of({ _tag: 'Unsupported', detail: `duplicate ico entry ${key}` }, subject)()),
        Effect.transposeOption,
    );

const frameWithinLimit = Frame.matchOrElse(
    {
        Intrinsic: () => true,
        Contain: ({ width, height }) => width <= MAX_DIMENSION && height <= MAX_DIMENSION,
    },
    ({ width }) => width <= MAX_DIMENSION,
);

const encode = Effect.fn('Ico.encode')(function* (images: readonly Uint8Array[], subject?: string) {
    const label = labelOf(subject);
    if (images.length === 0) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: 'ico requires at least one image' }, label)();
    }
    if (images.length > MAX_COUNT) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: `ico entry count ${images.length} exceeds ${MAX_COUNT}` }, label)();
    }
    const parsed = yield* Effect.forEach(images, (png) => Png.read(png, 'ico', label, checkDimension(label)), { concurrency: 'unbounded' });
    yield* requireUniqueDimensions(parsed, label);
    const directorySize = IcoDirectory.getSizeFromValue([]) + IcoEntry.fixedSize * parsed.length;
    const [total, entries] = Array.mapAccum(Array.zip(parsed, images), directorySize, (offset, [header, png]) => [
        offset + png.byteLength,
        {
            width: header.width,
            height: header.height,
            colorCount: header.colorType === Png.colorType.Indexed && header.bitDepth < 8 ? 1 << header.bitDepth : 0,
            reserved: 0,
            planes: 1,
            bitCount: header.bitDepth * SAMPLES_PER_PIXEL[header.colorType],
            size: png.byteLength,
            offset,
        },
    ]);
    if (total > 0xff_ff_ff_ff) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: 'ico exceeds 4 GiB limit' }, label)();
    }
    const directory = new Uint8Array(directorySize);
    IcoDirectory.write(entries, directory, 0);
    return Bytes.concat([directory, ...images]);
});

const decode = Effect.fn('Ico.decode')(function* (bytes: Uint8Array, subject?: string) {
    const label = labelOf(subject);
    const invalidHeader = IconographyError.of({ _tag: 'Unreadable', detail: 'invalid ico header' }, label);
    const [rawEntries, directoryEnd] = yield* Effect.try({ try: () => IcoDirectory.read(bytes, 0), catch: invalidHeader });
    if (!Array.isReadonlyArrayNonEmpty(rawEntries)) {
        return yield* invalidHeader();
    }
    const badBounds = rawEntries.findIndex(({ size, offset }) => size === 0 || offset < directoryEnd || offset + size > bytes.byteLength);
    if (badBounds !== -1) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: `invalid ico entry ${badBounds} bounds` }, label)();
    }
    const overlaps = pipe(
        rawEntries,
        Array.sortWith(Struct.get('offset'), Order.Number),
        Array.window(2),
        Array.some(([left, right]) => right.offset < left.offset + left.size),
    );
    if (overlaps) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'overlapping ico entries' }, label)();
    }
    const entries = yield* Effect.forEach(
        rawEntries,
        ({ width, height, size, offset }, index) => {
            const png = bytes.slice(offset, offset + size);
            return Png.read(png, 'ico', label, checkDimension(label, { index, width, height })).pipe(Effect.as({ width, height, png }));
        },
        { concurrency: 'unbounded' },
    );
    yield* requireUniqueDimensions(entries, label);
    return entries;
});

const render = Effect.fn('Ico.render')(function* (
    source: Master | Icon,
    options?: {
        readonly sizes?: readonly number[];
        readonly palette?: Palette;
        readonly frame?: (size: number) => typeof Frame.Type;
        readonly dpi?: number;
        readonly subject?: string;
    },
) {
    const renderer = yield* Renderer;
    const { sizes = [16, 32, 48], palette, frame: buildFrame, dpi, subject } = options ?? {};
    const label = labelOf(subject, Icon.resolve(source).baseDir);
    if (sizes.length === 0) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: 'ico requires at least one size' }, label)();
    }
    const invalidSize = sizes.find(Predicate.not(isDimension));
    if (invalidSize !== undefined) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: `ico size ${invalidSize} must be an integer in 1..${MAX_DIMENSION}` }, label)();
    }
    const frames = Array.dedupe(sizes).map((size) => buildFrame?.(size) ?? Frame.square(Icon.resolve(source, size), size));
    if (!frames.every(frameWithinLimit)) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: `ico frame exceeds ${MAX_DIMENSION}px` }, label)();
    }
    const renderOptions = {
        ...(palette === undefined ? {} : { palette }),
        ...(dpi === undefined ? {} : { dpi }),
    };
    const pngs = yield* Effect.forEach(frames, (frame) => renderer.png(source, { ...renderOptions, frame }), { concurrency: 'unbounded' });
    return yield* encode(pngs, label);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Ico = {
    encode,
    decode,
    render,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ico };
