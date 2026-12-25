import { getArrayCodec, getConstantCodec, getHiddenPrefixCodec, getI32Codec, getStructCodec, getU8Codec, getU16Codec, getU32Codec, transformCodec } from '@solana/codecs';
import { Array, Bytes, Effect, Number, Option, Order, Result, Schema, Struct } from 'effect';
import { encode, hasPngSignature } from 'fast-png';
import { IconographyError } from '#/errors';
import type { IconFamily } from '#/family';
import { Png } from '#/formats/png';
import { Frame } from '#/rendering/frame';
import { Renderer } from '#/rendering/renderer';

// --- [TYPES] ---------------------------------------------------------------------------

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

const CHANNEL_BITS: Readonly<Record<number, number>> = { 1: 8, 2: 8, 4: 8, 8: 8, 16: 5, 24: 8, 32: 8 };

const isSide: (side: number) => boolean = Schema.is(Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: MAX_DIMENSION })));
const Image = Png.check(Schema.makeFilter(({ width, height }) => isSide(width) && isSide(height), { expected: `an image of 1 to ${MAX_DIMENSION} pixels a side` }));

class Ico extends Schema.Class<Ico, { readonly brand: unique symbol }>('Ico')({ images: Schema.Array(Image).check(Schema.isMinLength(1)) }) {
    static readonly of = (pngs: Array.NonEmptyReadonlyArray<Uint8Array>, subject: string = 'ico'): Result.Result<Ico, IconographyError> =>
        Result.all(pngs.map((png) => Result.flatMap(Png.decode(png, subject), (image) => Result.map(validateSides([image.width, image.height], subject), () => image)))).pipe(Result.map((images) => Ico.make({ images })));

    static readonly render = Effect.fn('Ico.render')(function* (icon: IconFamily, { sizes, frame = (width) => Frame.cases.Square.make({ width }), ...rendition }: Omit<typeof Renderer.Rendition.Type, 'frame'> & { readonly sizes: Array.NonEmptyReadonlyArray<number>; readonly frame?: (size: number) => Frame }) {
        const { subject } = icon.select();
        yield* Effect.fromResult(validateSides(sizes, subject));
        const { png } = yield* Renderer;
        const pngs = yield* Effect.forEach(Array.dedupe(sizes), (size) => png(icon, { ...rendition, frame: frame(size) }), { concurrency: 'unbounded' });
        return yield* Effect.fromResult(Ico.of(pngs, subject));
    });

    static readonly decode = (bytes: Uint8Array, subject: string = 'ico'): Result.Result<Ico, IconographyError> => {
        const malformed = IconographyError.from({ _tag: 'Malformed', format: 'ico' }, subject);
        return Result.try({ try: () => Directory.decode(bytes), catch: malformed }).pipe(
            Result.filterOrFail(
                (entries) => {
                    const sections = [{ offset: 0, size: directoryEnd(entries.length) }, ...Array.sortWith(entries, Struct.get('offset'), Order.Number), { offset: bytes.byteLength, size: 0 }];
                    return Array.window(sections, 2).every(([left, right]) => left.offset + left.size <= right.offset);
                },
                () => malformed(),
            ),
            Result.flatMap((entries) =>
                Result.all(
                    entries.map(({ size, offset }) => {
                        const image = bytes.slice(offset, offset + size);
                        return Result.flatMap(hasPngSignature(image) ? Result.succeed(image) : bitmap(image, subject), (png) => Png.decode(png, subject));
                    }),
                ),
            ),
            Result.flatMap((images) => Result.try({ try: () => Ico.make({ images }), catch: malformed })),
        );
    };

    encode(): Uint8Array {
        const [, entries] = Array.mapAccum(this.images, directoryEnd(this.images.length), (offset, { bytes, ...image }) => [offset + bytes.byteLength, { ...Struct.pick(image, ['width', 'height', 'colorCount', 'bitCount']), reserved: 0, planes: 1, size: bytes.byteLength, offset }] as const);
        return Bytes.concat([new Uint8Array(Directory.encode(entries)), ...this.images.map(Struct.get('bytes'))]);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const validateSides = (sides: readonly number[], subject: string): Result.Result<void, IconographyError> => {
    const invalidSide = sides.find((side) => !isSide(side));
    return invalidSide === undefined ? Result.void : Result.fail(IconographyError.of({ _tag: 'Bounds', quantity: 'width', received: invalidSide, minimum: 1, maximum: MAX_DIMENSION }, subject));
};

const directoryEnd = (images: number): number => Directory.encode([]).byteLength + Entry.fixedSize * images;

const bitmap = (data: Uint8Array, subject: string): Result.Result<Uint8Array, IconographyError> =>
    Result.gen(function* () {
        const malformed = IconographyError.from({ _tag: 'Malformed', format: 'bmp' }, subject);
        const { headerSize, width, rawHeight, bitCount, compression, colorsUsed } = yield* Result.try({ try: () => DibHeader.decode(data), catch: malformed });
        const bits = yield* Result.fromOption(Option.fromUndefinedOr(compression === 0 ? CHANNEL_BITS[bitCount] : undefined), IconographyError.from({ _tag: 'Unsupported', format: 'bmp', variant: compression === 0 ? `${bitCount} bpp` : `compression ${compression}` }, subject));
        const height = Math.abs(rawHeight) / 2;
        const indexed = bitCount <= 8;
        const colors = colorsUsed > 0 || !indexed ? colorsUsed : 2 ** bitCount;
        const stride = (bitsPerPixel: number) => Math.ceil((width * bitsPerPixel) / 32) * 4;
        const pixelsAt = headerSize + colors * Dword.fixedSize;
        const maskAt = pixelsAt + stride(bitCount) * height;
        yield* headerSize < DibHeader.fixedSize || !isSide(width) || !isSide(height) || maskAt > data.byteLength ? Result.fail(malformed()) : Result.void;
        const bitsAt = (start: number, count: number) => ((data[start >>> 3] ?? 0) >>> (8 - count - (start & 7))) & (2 ** count - 1);
        const littleEndian = (start: number, count: number) => Number.sumAll(Array.makeBy(count, (index) => (data[start + index] ?? 0) * 256 ** index));
        const swatch = (index: number) => (index < colors ? Option.some(littleEndian(headerSize + index * Dword.fixedSize, Dword.fixedSize)) : Option.none());
        const channel = (color: number, place: number) => Math.round((((color >>> (place * bits)) & (2 ** bits - 1)) * 255) / (2 ** bits - 1));
        const pixels = yield* Result.fromOption(
            Option.all(
                Array.makeBy(height, (y) => (rawHeight < 0 ? y : height - 1 - y)).flatMap((row) =>
                    Array.makeBy(width, (x) => {
                        const start = (pixelsAt + row * stride(bitCount)) * 8 + x * bitCount;
                        return Option.map(indexed ? swatch(bitsAt(start, bitCount)) : Option.some(littleEndian(start / 8, bitCount / 8)), (color) => ({ color, masked: bitsAt((maskAt + row * stride(1)) * 8 + x, 1) === 1 }));
                    }),
                ),
            ),
            malformed,
        );
        const translucent = bitCount === 4 * bits && pixels.some(({ color }) => channel(color, 3) > 0);
        const opacity = translucent ? ({ color }: (typeof pixels)[number]) => channel(color, 3) : ({ masked }: (typeof pixels)[number]) => (masked ? 0 : 255);
        return encode({ width, height, depth: 8, channels: 4, data: Uint8Array.from(pixels.flatMap((pixel) => [channel(pixel.color, 2), channel(pixel.color, 1), channel(pixel.color, 0), opacity(pixel)])) });
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ico };
