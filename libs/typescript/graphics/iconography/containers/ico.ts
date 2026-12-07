import { getArrayCodec, getConstantCodec, getHiddenPrefixCodec, getI32Codec, getStructCodec, getU8Codec, getU16Codec, getU32Codec, transformCodec } from '@solana/codecs';
import { Array, Bytes, Effect, Option, Order, Schema, Struct } from 'effect';
import { encode, hasPngSignature } from 'fast-png';
import { readPng } from '#/containers/png';
import { IconographyError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MAX_DIMENSION = 256;

// --- [MODELS] --------------------------------------------------------------------------

const isDimension = Schema.is(Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: MAX_DIMENSION })));
const DimensionByte = transformCodec(
    getU8Codec(),
    (dimension: number) => dimension % MAX_DIMENSION,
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

const uniqueSizes = (subject: string) => (entries: readonly { readonly width: number; readonly height: number }[]) =>
    Array.findFirst(entries, ({ width, height }, index) => entries.findIndex((other) => other.width === width && other.height === height) !== index).pipe(
        Option.map(({ width, height }) => IconographyError.of({ _tag: 'Unsupported', detail: `duplicate ico entry ${width}x${height}` }, subject)()),
        Effect.transposeOption,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Ico = {
    encode: Effect.fn('Ico.encode')(function* (images: Array.NonEmptyReadonlyArray<Uint8Array>, subject: string = 'ico') {
        const headers = yield* Effect.forEach(
            images,
            (png) =>
                readPng(png, subject).pipe(
                    Effect.filterOrFail(
                        ({ width, height }) => isDimension(width) && isDimension(height),
                        ({ width, height }) => IconographyError.of({ _tag: 'Unsupported', detail: `ico entry ${width}x${height} outside 1..${MAX_DIMENSION}` }, subject)(),
                    ),
                ),
            { concurrency: 'unbounded' },
        ).pipe(Effect.tap(uniqueSizes(subject)));
        const [, entries] = Array.mapAccum(Array.zip(headers, images), IcoDirectory.getSizeFromValue([]) + IcoEntry.fixedSize * images.length, (offset, [{ width, height, depth, channels, palette }, png]) => [
            offset + png.byteLength,
            { width, height, colorCount: palette !== undefined && depth < 8 ? 1 << depth : 0, reserved: 0, planes: 1, bitCount: depth * channels, size: png.byteLength, offset },
        ]);
        const directory = yield* Effect.try({ try: () => IcoDirectory.encode(entries), catch: IconographyError.of({ _tag: 'Unsupported', detail: 'ico exceeds its 16-bit count or 32-bit offsets' }, subject) });
        return Bytes.concat([new Uint8Array(directory), ...images]);
    }),
    decode: Effect.fn('Ico.decode')(function* (bytes: Uint8Array, subject: string = 'ico') {
        const [entries, end] = yield* Effect.try({ try: () => IcoDirectory.read(bytes, 0), catch: IconographyError.of({ _tag: 'Unreadable', detail: 'invalid ico header' }, subject) });
        yield* Effect.when(
            IconographyError.of({ _tag: 'Unreadable', detail: 'invalid ico directory' }, subject)(),
            Effect.succeed(Array.isReadonlyArrayEmpty(entries) || entries.some(({ size, offset }) => size === 0 || offset < end || offset + size > bytes.byteLength) || Array.window(Array.sortWith(entries, Struct.get('offset'), Order.Number), 2).some(([left, right]) => right.offset < left.offset + left.size)),
        );
        return yield* Effect.forEach(
            entries.map(({ width, height, size, offset }) => ({ width, height, data: bytes.subarray(offset, offset + size) })),
            ({ width, height, data }) =>
                hasPngSignature(data)
                    ? readPng(data, subject).pipe(
                          Effect.filterOrFail(
                              (png) => png.width === width && png.height === height,
                              () => IconographyError.of({ _tag: 'Unreadable', detail: 'ico png size differs from its directory entry' }, subject)(),
                          ),
                          Effect.as({ width, height, png: data.slice() }),
                      )
                    : Effect.gen(function* () {
                          const { headerSize, rawHeight, bpp, colorsUsed } = yield* Effect.try({ try: () => DibHeader.decode(data), catch: IconographyError.of({ _tag: 'Unreadable', detail: 'invalid ico bmp header' }, subject) }).pipe(
                              Effect.filterOrFail(
                                  (header) => header.headerSize >= DibHeader.fixedSize && header.planes === 1 && header.compression === 0 && (header.bpp === 24 || header.bpp === 32),
                                  (header) => IconographyError.of({ _tag: 'Unsupported', detail: `ico bmp of ${header.bpp} bits per pixel` }, subject)(),
                              ),
                              Effect.filterOrFail(
                                  (header) => header.width === width && Math.abs(header.rawHeight) === 2 * height,
                                  () => IconographyError.of({ _tag: 'Unreadable', detail: 'ico bmp size differs from its directory entry' }, subject)(),
                              ),
                          );
                          const channels = bpp >>> 3;
                          const xorStride = Math.ceil((width * channels) / 4) * 4;
                          const andStride = Math.ceil(width / 32) * 4;
                          const xorBase = headerSize + colorsUsed * 4;
                          const andBase = xorBase + xorStride * height;
                          yield* Effect.when(IconographyError.of({ _tag: 'Unreadable', detail: 'truncated ico bmp pixel data' }, subject)(), Effect.succeed(andBase > data.byteLength));
                          const andMask = andBase + andStride * height <= data.byteLength ? data.subarray(andBase) : new Uint8Array();
                          const pixels = Array.makeBy(height, (y) => (rawHeight < 0 ? y : height - 1 - y)).flatMap((row) => Array.makeBy(width, (x) => ({ at: xorBase + row * xorStride + x * channels, mask: 255 - 255 * (((andMask[row * andStride + (x >>> 3)] ?? 0) >>> (7 - (x & 7))) & 1) })));
                          const fromMask = channels === 3 || (andMask.byteLength > 0 && pixels.every(({ at }) => data[at + 3] === 0));
                          return { width, height, png: encode({ width, height, data: Uint8Array.from(pixels.flatMap(({ at, mask }) => [data[at + 2] ?? 0, data[at + 1] ?? 0, data[at] ?? 0, fromMask ? mask : (data[at + 3] ?? 0)])), depth: 8, channels: 4 }) };
                      }),
            { concurrency: 'unbounded' },
        ).pipe(Effect.tap(uniqueSizes(subject)));
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ico };
