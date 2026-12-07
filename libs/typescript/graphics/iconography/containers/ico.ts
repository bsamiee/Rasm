import { getArrayCodec, getConstantCodec, getHiddenPrefixCodec, getI32Codec, getStructCodec, getU8Codec, getU16Codec, getU32Codec, transformCodec } from '@solana/codecs';
import { Array, Bytes, Effect, Option, Order, Record, Schema, Struct, pipe } from 'effect';
import * as FastPng from 'fast-png';
import { Png } from '#/containers/png';
import { IconographyError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface EntryBounds {
    readonly index: number;
    readonly width: number;
    readonly height: number;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MAX_DIMENSION = 256;
const MAX_COUNT = 0xff_ff;
const MAX_UINT32 = 0xff_ff_ff_ff;

// --- [MODELS] --------------------------------------------------------------------------

const Dimension = Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: MAX_DIMENSION }));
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

const checkDimension = (subject: string, expected?: EntryBounds) =>
    Effect.fnUntraced(function* (width: number, height: number) {
        yield* IconographyError.ensure(width <= MAX_DIMENSION && height <= MAX_DIMENSION, { _tag: 'Unsupported', detail: `ico entry ${width}x${height} outside 1..${MAX_DIMENSION}` }, subject);
        yield* IconographyError.ensure(expected === undefined || (width === expected.width && height === expected.height), { _tag: 'Unreadable', detail: `ico entry ${expected?.index ?? 0} dimension mismatch` }, subject);
    });

const requireUniqueDimensions = (entries: readonly { readonly width: number; readonly height: number }[], subject: string) =>
    pipe(
        entries,
        Array.groupBy(({ width, height }) => `${width}x${height}`),
        Record.findFirst((group) => group.length > 1),
        Option.map(([key]) => IconographyError.of({ _tag: 'Unsupported', detail: `duplicate ico entry ${key}` }, subject)()),
        Effect.transposeOption,
    );

const readAndAlpha = (bytes: Uint8Array, andBase: number | undefined, andStride: number, srcRow: number, x: number): number => (andBase !== undefined && ((bytes[andBase + srcRow * andStride + (x >>> 3)] ?? 0) & (0x80 >>> (x & 7))) !== 0 ? 0 : 255);

const decodeBmpEntry = Effect.fnUntraced(function* (bytes: Uint8Array, subject: string, expected: EntryBounds) {
    yield* IconographyError.ensure(bytes.byteLength >= DibHeader.fixedSize, { _tag: 'Unreadable', detail: 'truncated ico bmp entry' }, subject);
    const { headerSize, width, rawHeight, planes, bpp, compression, colorsUsed } = DibHeader.decode(bytes);
    yield* IconographyError.ensure(headerSize >= DibHeader.fixedSize && planes === 1 && compression === 0 && (bpp === 24 || bpp === 32), { _tag: 'Unsupported', detail: `unsupported ico bmp format (${bpp}bpp)` }, subject);
    const topDown = rawHeight < 0;
    const height = Math.abs(rawHeight) / 2;
    yield* IconographyError.ensure(Number.isInteger(height) && width > 0 && height > 0, { _tag: 'Unreadable', detail: 'invalid ico bmp dimensions' }, subject);
    yield* checkDimension(subject, expected)(width, height);
    const bytesPerPixel = bpp >>> 3;
    const xorBase = headerSize + colorsUsed * 4;
    const xorStride = Math.ceil((width * bytesPerPixel) / 4) * 4;
    const xorEnd = xorBase + xorStride * height;
    yield* IconographyError.ensure(xorEnd <= bytes.byteLength, { _tag: 'Unreadable', detail: 'truncated ico bmp pixel data' }, subject);
    const andStride = Math.ceil(width / 32) * 4;
    const andBase = xorEnd + andStride * height <= bytes.byteLength ? xorEnd : undefined;
    const pixelCount = width * height;
    const rgba = new Uint8Array(pixelCount * 4);
    let hasAlpha = false;
    for (let pixel = 0; pixel < pixelCount; pixel += 1) {
        const x = pixel % width;
        const srcRow = topDown ? (pixel - x) / width : height - 1 - (pixel - x) / width;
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
        rgba[pixel * 4 + 3] = readAndAlpha(bytes, andBase, andStride, topDown ? (pixel - x) / width : height - 1 - (pixel - x) / width, x);
    }
    return { width, height, png: FastPng.encode({ width, height, data: rgba, depth: 8, channels: 4 }) } as const;
});

const encode = Effect.fn('Ico.encode')(function* (images: readonly Uint8Array[], subject?: string) {
    const label = IconographyError.label('ico', subject);
    yield* IconographyError.ensure(images.length > 0, { _tag: 'Unsupported', detail: 'ico requires at least one image' }, label);
    yield* IconographyError.ensure(images.length <= MAX_COUNT, { _tag: 'Unsupported', detail: `ico entry count ${images.length} exceeds ${MAX_COUNT}` }, label);
    const parsed = yield* Effect.forEach(images, (png) => Png.read(png, 'ico', label, checkDimension(label)), { concurrency: 'unbounded' });
    yield* requireUniqueDimensions(parsed, label);
    const directorySize = IcoDirectory.getSizeFromValue([]) + IcoEntry.fixedSize * parsed.length;
    const [total, entries] = Array.mapAccum(Array.zip(parsed, images), directorySize, (offset, [header, png]) => [
        offset + png.byteLength,
        { width: header.width, height: header.height, colorCount: header.indexed && header.depth < 8 ? 1 << header.depth : 0, reserved: 0, planes: 1, bitCount: header.depth * header.channels, size: png.byteLength, offset },
    ]);
    yield* IconographyError.ensure(total <= MAX_UINT32, { _tag: 'Unsupported', detail: 'ico exceeds 4 GiB limit' }, label);
    const directory = new Uint8Array(directorySize);
    IcoDirectory.write(entries, directory, 0);
    return Bytes.concat([directory, ...images]);
});

const decode = Effect.fn('Ico.decode')(function* (bytes: Uint8Array, subject?: string) {
    const label = IconographyError.label('ico', subject);
    const invalidHeader = IconographyError.of({ _tag: 'Unreadable', detail: 'invalid ico header' }, label);
    const [rawEntries, directoryEnd] = yield* Effect.try({ try: () => IcoDirectory.read(bytes, 0), catch: invalidHeader });
    const nonEmptyEntries = yield* Effect.fromOption(Option.liftPredicate(rawEntries, Array.isReadonlyArrayNonEmpty), invalidHeader);
    const badBounds = nonEmptyEntries.findIndex(({ size, offset }) => size === 0 || offset < directoryEnd || offset + size > bytes.byteLength);
    yield* IconographyError.ensure(badBounds === -1, { _tag: 'Unreadable', detail: `invalid ico entry ${badBounds} bounds` }, label);
    const overlaps = pipe(
        nonEmptyEntries,
        Array.sortWith(Struct.get('offset'), Order.Number),
        Array.window(2),
        Array.some(([left, right]) => right.offset < left.offset + left.size),
    );
    yield* IconographyError.ensure(!overlaps, { _tag: 'Unreadable', detail: 'overlapping ico entries' }, label);
    const entries = yield* Effect.forEach(
        nonEmptyEntries,
        ({ width, height, size, offset }, index) => {
            const entry = bytes.subarray(offset, offset + size);
            const expected: EntryBounds = { index, width, height };
            return FastPng.hasPngSignature(entry) ? Png.read(entry, 'ico', label, checkDimension(label, expected)).pipe(Effect.as({ width, height, png: new Uint8Array(entry) })) : decodeBmpEntry(entry, label, expected);
        },
        { concurrency: 'unbounded' },
    );
    yield* requireUniqueDimensions(entries, label);
    return entries;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Ico = { Dimension, maxDimension: MAX_DIMENSION, encode, decode } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ico };
