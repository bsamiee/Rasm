import { getArrayCodec, getConstantCodec, getHiddenPrefixCodec, getI32Codec, getStructCodec, getU8Codec, getU16Codec, getU32Codec, transformCodec } from '@solana/codecs';
import { Array, Bytes, Effect, Option, Order, Result, Schema, Struct } from 'effect';
import { encode, hasPngSignature } from 'fast-png';
import { IconographyError } from '#/errors';
import type { IconFamily } from '#/family';
import { Png } from '#/formats/png';
import { Renderer } from '#/rendering/renderer';

// --- [VALUES] --------------------------------------------------------------------------

const CHANNEL_BITS: Readonly<Record<number, number>> = { 1: 8, 2: 8, 4: 8, 8: 8, 16: 5, 24: 8, 32: 8 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CODECS]

const Byte = getU8Codec();
const Word = getU16Codec();
const Dword = getU32Codec();
const Long = getI32Codec();

const MAX_DIMENSION = 2 ** (8 * Byte.fixedSize);

const DimensionByte = transformCodec(
    Byte,
    (dimension: number) => dimension % MAX_DIMENSION,
    (byte: number) => (byte === 0 ? MAX_DIMENSION : byte),
);

const Entry = getStructCodec([
    ['width', DimensionByte],
    ['height', DimensionByte],
    ['colorCount', DimensionByte],
    ['reserved', Byte],
    ['planes', Word],
    ['bitCount', Word],
    ['size', Dword],
    ['offset', Dword],
]);

const Directory = getHiddenPrefixCodec(getArrayCodec(Entry, { size: Word }), [getConstantCodec(Uint8Array.fromHex('00000100'))]);

const DibHeader = getStructCodec([
    ['headerSize', Dword],
    ['width', Long],
    ['rawHeight', Long],
    ['planes', Word],
    ['bitCount', Word],
    ['compression', Dword],
    ['imageSize', Dword],
    ['xPixelsPerMeter', Long],
    ['yPixelsPerMeter', Long],
    ['colorsUsed', Dword],
    ['colorsImportant', Dword],
]);

// --- [SCHEMAS]

const Image = Png.check(Schema.makeFilter(({ width, height }) => isSide(width) && isSide(height), { expected: `an image of 1 to ${MAX_DIMENSION} pixels a side` }));

class Ico extends Schema.Class<Ico, { readonly brand: unique symbol }>('Ico')({ images: Schema.Array(Image).check(Schema.isMinLength(1)) }) {
    static readonly of = (pngs: Array.NonEmptyReadonlyArray<Uint8Array>, subject: string = 'ico'): Result.Result<Ico, IconographyError> =>
        Result.all(pngs.map((png) => Result.flatMap(Png.decode(png, subject), (image) => Result.map(validateSides([image.width, image.height], subject), () => image)))).pipe(Result.map((images) => Ico.make({ images })));

    static readonly render = Effect.fn('Ico.render')(function* (icon: IconFamily, { sizes, ...options }: NonNullable<Parameters<typeof Renderer.pngs>[2]> & { readonly sizes: Array.NonEmptyReadonlyArray<number> }) {
        const { subject } = icon.select();
        yield* Effect.fromResult(validateSides(sizes, subject));
        const pngs = yield* Renderer.pngs(icon, Array.dedupe(sizes), options);
        return yield* Effect.fromResult(Ico.of(Array.map(pngs, Struct.get('bytes')), subject));
    });

    static readonly decode = (bytes: Uint8Array, subject: string = 'ico'): Result.Result<Ico, IconographyError> => {
        const malformedError = IconographyError.from({ _tag: 'Malformed', format: 'ico' }, subject);
        return Result.try({ try: () => Directory.decode(bytes), catch: malformedError }).pipe(
            Result.filterOrFail(
                (entries) => {
                    const sections = [{ offset: 0, size: directoryEnd(entries.length) }, ...Array.sortWith(entries, Struct.get('offset'), Order.Number), { offset: bytes.byteLength, size: 0 }];
                    return Array.window(sections, 2).every(([left, right]) => left.offset + left.size <= right.offset);
                },
                () => malformedError(),
            ),
            Result.flatMap((entries) =>
                Result.all(
                    entries.map(({ size, offset }) => {
                        const image = bytes.slice(offset, offset + size);
                        return Result.flatMap(hasPngSignature(image) ? Result.succeed(image) : bitmap(image, subject), (png) => Png.decode(png, subject));
                    }),
                ),
            ),
            Result.flatMap((images) => Result.try({ try: () => Ico.make({ images }), catch: malformedError })),
        );
    };

    encode(): Uint8Array {
        const [, entries] = Array.mapAccum(this.images, directoryEnd(this.images.length), (offset, { bytes, ...image }) => [offset + bytes.byteLength, { ...Struct.pick(image, ['width', 'height', 'colorCount', 'bitCount']), reserved: 0, planes: 1, size: bytes.byteLength, offset }] as const);
        return Bytes.concat([new Uint8Array(Directory.encode(entries)), ...this.images.map(Struct.get('bytes'))]);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSide: (side: number) => boolean = Schema.is(Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: MAX_DIMENSION })));

const validateSides = (sides: readonly number[], subject: string): Result.Result<void, IconographyError> => {
    const invalidSide = sides.find((side) => !isSide(side));
    return invalidSide === undefined ? Result.void : Result.fail(IconographyError.of({ _tag: 'Bounds', quantity: 'width', received: invalidSide, minimum: 1, maximum: MAX_DIMENSION }, subject));
};

const directoryEnd = (images: number): number => Directory.getSizeFromValue([]) + Entry.fixedSize * images;

const bitmap = (data: Uint8Array, subject: string): Result.Result<Uint8Array, IconographyError> =>
    Result.gen(function* () {
        const malformedError = IconographyError.from({ _tag: 'Malformed', format: 'bmp' }, subject);
        const { headerSize, width, rawHeight, bitCount, compression, colorsUsed } = yield* Result.try({ try: () => DibHeader.decode(data), catch: malformedError });
        const bits = yield* Result.fromOption(Option.fromUndefinedOr(compression === 0 ? CHANNEL_BITS[bitCount] : undefined), IconographyError.from({ _tag: 'Unsupported', format: 'bmp', variant: compression === 0 ? `${bitCount} bpp` : `compression ${compression}` }, subject));
        const height = Math.abs(rawHeight) / 2;
        const isIndexed = bitCount <= 8;
        const colors = colorsUsed > 0 || !isIndexed ? colorsUsed : 2 ** bitCount;
        const stride = (bitsPerPixel: number) => Math.ceil((width * bitsPerPixel) / (8 * Dword.fixedSize)) * Dword.fixedSize;
        const pixelStride = stride(bitCount);
        const maskStride = stride(1);
        const pixelOffset = headerSize + colors * Dword.fixedSize;
        const maskOffset = pixelOffset + pixelStride * height;
        yield* headerSize < DibHeader.fixedSize || !isSide(width) || !isSide(height) || maskOffset > data.byteLength ? Result.fail(malformedError()) : Result.void;
        const readBits = (start: number, count: number) => ((data[start >>> 3] ?? 0) >>> (8 - count - (start & 7))) & (2 ** count - 1);
        const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
        const paletteColor = (index: number) => (index < colors ? Option.some(view.getUint32(headerSize + index * Dword.fixedSize, true)) : Option.none());
        const directColor = (start: number) => (bitCount === 32 ? view.getUint32(start, true) : view.getUint16(start, true) | (bitCount === 24 ? view.getUint8(start + Word.fixedSize) << 16 : 0));
        const channel = (color: number, place: number) => Math.round((((color >>> (place * bits)) & (2 ** bits - 1)) * 255) / (2 ** bits - 1));
        const pixels = yield* Result.fromOption(
            Option.all(
                Array.makeBy(height, (y) => (rawHeight < 0 ? y : height - 1 - y)).flatMap((row) =>
                    Array.makeBy(width, (x) => {
                        const start = (pixelOffset + row * pixelStride) * 8 + x * bitCount;
                        return Option.map(isIndexed ? paletteColor(readBits(start, bitCount)) : Option.some(directColor(start / 8)), (color) => ({ color, isMasked: readBits((maskOffset + row * maskStride) * 8 + x, 1) === 1 }));
                    }),
                ),
            ),
            malformedError,
        );
        const hasAlpha = bitCount === 4 * bits && pixels.some(({ color }) => channel(color, 3) > 0);
        const opacity = hasAlpha ? ({ color }: (typeof pixels)[number]) => channel(color, 3) : ({ isMasked }: (typeof pixels)[number]) => (isMasked ? 0 : 255);
        return encode({ width, height, depth: 8, channels: 4, data: Uint8Array.from(pixels.flatMap((pixel) => [channel(pixel.color, 2), channel(pixel.color, 1), channel(pixel.color, 0), opacity(pixel)])) });
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ico };
