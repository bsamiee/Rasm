import { getArrayCodec, getConstantCodec, getHiddenPrefixCodec, getI32Codec, getStructCodec, getU8Codec, getU16Codec, getU32Codec, transformCodec } from '@solana/codecs';
import { Array, Bytes, Effect, Option, Order, Predicate, Record, Schema, String, Struct, pipe } from 'effect';
import { encode as encodePng, hasPngSignature } from 'fast-png';
import { Png } from '#/containers/png';
import { IconographyError } from '#/error';
import { Frame } from '#/frame';
import { Icon } from '#/icon';
import type { Master } from '#/master';
import { Renderer } from '#/renderer';
import type { Theme } from '#/theme';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MAX_DIMENSION = 256;
const MAX_COUNT = 0xff_ff;
const MAX_UINT32 = 0xff_ff_ff_ff;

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
const DibHeader = getStructCodec([
    ['headerSize', getU32Codec()],
    ['width', getI32Codec()],
    ['rawHeight', getI32Codec()],
    ['planes', getU16Codec()],
    ['bpp', getU16Codec()],
    ['compression', getU32Codec()],
    ['imageSize', getU32Codec()],
    ['xPpm', getI32Codec()],
    ['yPpm', getI32Codec()],
    ['colorsUsed', getU32Codec()],
    ['colorsImportant', getU32Codec()],
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const labelOf = (subject?: string, fallback: Option.Option<string> = Option.none()): string => Option.getOrElse(Option.firstSomeOf([Option.filter(Option.fromUndefinedOr(subject?.trim()), String.isNonEmpty), fallback]), () => 'ico');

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

const readAndAlpha = (bytes: Uint8Array, andBase: number | undefined, andStride: number, srcRow: number, x: number): number => (andBase !== undefined && ((bytes[andBase + srcRow * andStride + (x >>> 3)] ?? 0) & (0x80 >>> (x & 7))) !== 0 ? 0 : 255);

const decodeBmpEntry = Effect.fnUntraced(function* (bytes: Uint8Array, subject: string, expected: NonNullable<Parameters<typeof checkDimension>[1]>) {
    if (bytes.byteLength < DibHeader.fixedSize) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'truncated ico bmp entry' }, subject)();
    }
    const { headerSize, width, rawHeight, planes, bpp, compression, colorsUsed } = DibHeader.decode(bytes);
    if (headerSize < DibHeader.fixedSize || planes !== 1 || compression !== 0 || (bpp !== 24 && bpp !== 32)) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: `unsupported ico bmp format (${bpp}bpp)` }, subject)();
    }
    const topDown = rawHeight < 0;
    const height = Math.abs(rawHeight) / 2;
    if (!Number.isInteger(height) || width <= 0 || height <= 0) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'invalid ico bmp dimensions' }, subject)();
    }
    yield* checkDimension(subject, expected)(width, height);
    const bytesPerPixel = bpp >>> 3;
    const xorBase = headerSize + colorsUsed * 4;
    const xorStride = Math.ceil((width * bytesPerPixel) / 4) * 4;
    const xorEnd = xorBase + xorStride * height;
    if (xorEnd > bytes.byteLength) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'truncated ico bmp pixel data' }, subject)();
    }
    const andStride = Math.ceil(width / 32) * 4;
    const andBase = xorEnd + andStride * height <= bytes.byteLength ? xorEnd : undefined;
    const pixelCount = width * height;
    const rgba = new Uint8Array(pixelCount * 4);
    let hasAlpha = false;
    for (let pixel = 0; pixel < pixelCount; pixel += 1) {
        const x = pixel % width;
        const y = (pixel - x) / width;
        const srcRow = topDown ? y : height - 1 - y;
        const src = xorBase + srcRow * xorStride + x * bytesPerPixel;
        const dst = pixel * 4;
        const alpha = bpp === 32 ? (bytes[src + 3] ?? 0) : readAndAlpha(bytes, andBase, andStride, srcRow, x);
        hasAlpha ||= alpha !== 0;
        rgba[dst] = bytes[src + 2] ?? 0;
        rgba[dst + 1] = bytes[src + 1] ?? 0;
        rgba[dst + 2] = bytes[src] ?? 0;
        rgba[dst + 3] = alpha;
    }
    const fallbackPixels = bpp === 32 && andBase !== undefined && !hasAlpha ? pixelCount : 0;
    for (let pixel = 0; pixel < fallbackPixels; pixel += 1) {
        const x = pixel % width;
        const y = (pixel - x) / width;
        const srcRow = topDown ? y : height - 1 - y;
        rgba[pixel * 4 + 3] = readAndAlpha(bytes, andBase, andStride, srcRow, x);
    }
    return { width, height, png: encodePng({ width, height, data: rgba, depth: 8, channels: 4 }) } as const;
});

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
            colorCount: header.indexed && header.depth < 8 ? 1 << header.depth : 0,
            reserved: 0,
            planes: 1,
            bitCount: header.depth * header.channels,
            size: png.byteLength,
            offset,
        },
    ]);
    if (total > MAX_UINT32) {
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
            const entry = bytes.subarray(offset, offset + size);
            const expected = { index, width, height };
            return hasPngSignature(entry) ? Png.read(entry, 'ico', label, checkDimension(label, expected)).pipe(Effect.as({ width, height, png: new Uint8Array(entry) })) : decodeBmpEntry(entry, label, expected);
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
        readonly theme?: Theme;
        readonly frame?: (size: number) => Frame;
        readonly dpi?: number;
        readonly subject?: string;
    },
) {
    const renderer = yield* Renderer;
    const { sizes = [16, 32, 48], theme, frame: buildFrame, dpi, subject } = options ?? {};
    const master = Icon.resolve(source);
    const label = labelOf(
        subject,
        Option.orElse(master.sourcePath, () => master.baseDir),
    );
    if (sizes.length === 0) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: 'ico requires at least one size' }, label)();
    }
    const invalidSize = sizes.find(Predicate.not(isDimension));
    if (invalidSize !== undefined) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: `ico size ${invalidSize} must be an integer in 1..${MAX_DIMENSION}` }, label)();
    }
    const frames = yield* Effect.forEach(Array.dedupe(sizes), (size) =>
        Effect.try({
            try: () => buildFrame?.(size) ?? Frame.square(Icon.resolve(source, size), size),
            catch: IconographyError.of({ _tag: 'Unsupported', detail: `invalid ico frame for ${size}px` }, label),
        }),
    );
    if (!frames.every(frameWithinLimit)) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: `ico frame exceeds ${MAX_DIMENSION}px` }, label)();
    }
    const renderOptions = {
        ...(theme === undefined ? {} : { theme }),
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
