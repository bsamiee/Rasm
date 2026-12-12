import { getArrayCodec, getBitArrayDecoder, getConstantCodec, getHiddenPrefixCodec, getI32Codec, getStructCodec, getU8Codec, getU16Codec, getU32Codec, transformCodec } from '@solana/codecs';
import { Array, Bytes, Effect, Match, Number, Option, Order, Schema, Struct } from 'effect';
import { encode, hasPngSignature } from 'fast-png';
import { readPng } from '#/containers/read-png';
import { IconographyError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

const Byte = getU8Codec();
const span = 2 ** (8 * Byte.fixedSize);
const isDimension = Schema.is(Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: span })));
const DimensionByte = transformCodec(
    Byte,
    (dimension: number) => dimension % span,
    (byte: number) => (byte === 0 ? span : byte),
);
const IcoEntry = getStructCodec([
    ['width', DimensionByte],
    ['height', DimensionByte],
    ['colorCount', Byte],
    ['reserved', Byte],
    ['planes', getU16Codec()],
    ['bitCount', getU16Codec()],
    ['size', getU32Codec()],
    ['offset', getU32Codec()],
]);
const IcoDirectory = getHiddenPrefixCodec(getArrayCodec(IcoEntry, { size: getU16Codec(), requireSizePrefix: true }), [getConstantCodec(Uint8Array.fromHex('00000100'))]);
const Dword = getU32Codec();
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
const channelWidth = Match.type<number>().pipe(
    Match.when(16, () => 5),
    Match.whenOr(1, 2, 4, 8, 24, 32, () => 8),
    Match.option,
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const uniqueSizes = (subject: string) => (entries: readonly { readonly width: number; readonly height: number }[]) =>
    Array.findFirst(entries, ({ width, height }, index) => entries.findIndex((other) => other.width === width && other.height === height) !== index).pipe(
        Option.map(({ width, height }) => IconographyError.of({ _tag: 'Conflict', key: `${width}x${height}` }, subject)),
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
                        ({ width, height }) => IconographyError.of({ _tag: 'Bounds', ...(isDimension(width) ? { quantity: 'height', received: height } : { quantity: 'width', received: width }), minimum: 1, maximum: span }, subject),
                    ),
                ),
            { concurrency: 'unbounded' },
        ).pipe(Effect.tap(uniqueSizes(subject)));
        const [, entries] = Array.mapAccum(Array.zip(headers, images), IcoDirectory.getSizeFromValue([]) + IcoEntry.fixedSize * images.length, (offset, [{ width, height, depth, channels, palette }, png]) => [
            offset + png.byteLength,
            { width, height, colorCount: palette !== undefined && depth < 8 ? 1 << depth : 0, reserved: 0, planes: 1, bitCount: depth * channels, size: png.byteLength, offset },
        ]);
        const directory = yield* Effect.try({ try: () => IcoDirectory.encode(entries), catch: IconographyError.range('ico', subject) });
        return Bytes.concat([new Uint8Array(directory), ...images]);
    }),
    decode: Effect.fn('Ico.decode')(function* (bytes: Uint8Array, subject: string = 'ico') {
        const malformed = IconographyError.from({ _tag: 'Malformed', format: 'ico' }, subject);
        const [entries, end] = yield* Effect.try({ try: () => IcoDirectory.read(bytes, 0), catch: malformed });
        if (Array.isReadonlyArrayEmpty(entries) || entries.some(({ size, offset }) => size === 0 || offset < end || offset + size > bytes.byteLength) || Array.window(Array.sortWith(entries, Struct.get('offset'), Order.Number), 2).some(([left, right]) => right.offset < left.offset + left.size)) {
            return yield* malformed();
        }
        return yield* Effect.forEach(
            entries,
            ({ width, height, size, offset }) => {
                const data = bytes.subarray(offset, offset + size);
                return hasPngSignature(data)
                    ? readPng(data, subject).pipe(
                          Effect.filterOrFail(
                              (png) => png.width === width && png.height === height,
                              () => malformed(),
                          ),
                          Effect.as({ width, height, png: data.slice() }),
                      )
                    : Effect.gen(function* () {
                          const malformedBmp = IconographyError.from({ _tag: 'Malformed', format: 'bmp' }, subject);
                          const { headerSize, rawHeight, bpp, compression, colorsUsed } = yield* Effect.try({ try: () => DibHeader.decode(data), catch: malformedBmp }).pipe(
                              Effect.filterOrFail(
                                  (header) => header.headerSize >= DibHeader.fixedSize && header.planes === 1 && header.width === width && Math.abs(header.rawHeight) === 2 * height,
                                  () => malformedBmp(),
                              ),
                          );
                          const bits = yield* channelWidth(bpp).pipe(
                              Option.filter(() => compression === 0),
                              Option.match({
                                  onNone: () => IconographyError.of({ _tag: 'Unsupported', format: 'bmp', variant: compression === 0 ? `${bpp} bpp` : `compression ${compression}` }, subject),
                                  onSome: Effect.succeed,
                              }),
                          );
                          const indexed = bpp <= 8;
                          const palette = colorsUsed > 0 || !indexed ? colorsUsed : 2 ** bpp;
                          const xorBase = headerSize + palette * Dword.fixedSize;
                          const xorStride = Math.ceil((width * bpp) / (8 * Dword.fixedSize)) * Dword.fixedSize;
                          const andStride = Math.ceil(width / (8 * Dword.fixedSize)) * Dword.fixedSize;
                          const andBase = xorBase + xorStride * height;
                          if (andBase > data.byteLength) {
                              return yield* malformedBmp();
                          }
                          const rows = Array.makeBy(height, (y) => (rawHeight < 0 ? y : height - 1 - y));
                          const samples = rows.flatMap((row) =>
                              Array.makeBy(width, (x) => {
                                  const bit = (row * xorStride + xorBase) * 8 + x * bpp;
                                  return indexed ? ((data[bit >>> 3] ?? 0) >>> (8 - bpp - (bit & 7))) & (2 ** bpp - 1) : Number.sumAll(Array.makeBy(bpp / 8, (index) => (data[(bit >>> 3) + index] ?? 0) * 2 ** (8 * index)));
                              }),
                          );
                          if (indexed && samples.some((index) => index >= palette)) {
                              return yield* malformedBmp();
                          }
                          const colors = indexed ? samples.map((index) => Dword.decode(data, headerSize + index * Dword.fixedSize)) : samples;
                          const channel = (color: number, place: number) => Math.round((((color >>> (place * bits)) & (2 ** bits - 1)) * 255) / (2 ** bits - 1));
                          const straight = colors.map((color) => channel(color, 3));
                          const alphas =
                              bpp === 4 * bits && straight.some((value) => value > 0)
                                  ? straight
                                  : rows.flatMap((row) =>
                                        andBase + (row + 1) * andStride <= data.byteLength
                                            ? getBitArrayDecoder(andStride)
                                                  .decode(data, andBase + row * andStride)
                                                  .slice(0, width)
                                                  .map((transparent) => (transparent ? 0 : 255))
                                            : Array.makeBy(width, () => 255),
                                    );
                          return { width, height, png: encode({ width, height, depth: 8, channels: 4, data: Uint8Array.from(Array.zip(colors, alphas).flatMap(([color, alpha]) => [channel(color, 2), channel(color, 1), channel(color, 0), alpha])) }) };
                      });
            },
            { concurrency: 'unbounded' },
        ).pipe(Effect.tap(uniqueSizes(subject)));
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ico };
