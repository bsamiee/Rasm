import { getArrayCodec, getConstantCodec, getHiddenPrefixCodec, getI32Codec, getStructCodec, getU8Codec, getU16Codec, getU32Codec, transformCodec } from '@solana/codecs';
import { Array, Bytes, Effect, Match, Number, Option, Schema, Struct } from 'effect';
import { encode, hasPngSignature } from 'fast-png';
import { Png } from '#/containers/png';
import { IconographyError } from '#/errors';
import type { IconFamily } from '#/family';
import { Frame } from '#/rendering/frame';
import { Renderer } from '#/rendering/renderer';

// --- [TYPES] ---------------------------------------------------------------------------

const Byte = getU8Codec();
const Word = getU16Codec();
const Dword = getU32Codec();
const Long = getI32Codec();
const LARGEST = 2 ** (8 * Byte.fixedSize);
const DimensionByte = transformCodec(
    Byte,
    (dimension: number) => dimension % LARGEST,
    (byte: number) => (byte === 0 ? LARGEST : byte),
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

const Image = Png.check(Schema.makeFilter(({ width, height }) => [width, height].every((side) => side > 0 && side <= LARGEST), { expected: `an image of 1 to ${LARGEST} pixels a side` }));

class Ico extends Schema.Class<Ico, { readonly brand: unique symbol }>('Ico')({ images: Schema.Array(Image).check(Schema.isMinLength(1)) }) {
    static readonly render = Effect.fn('Ico.render')(function* (icon: IconFamily, { sizes, frame = (width) => Frame.cases.PixelGrid.make({ width }), ...rendition }: Omit<typeof Renderer.Rendition.Type, 'frame'> & { readonly sizes: Array.NonEmptyReadonlyArray<number>; readonly frame?: (size: number) => Frame }) {
        const { png } = yield* Renderer;
        const images = yield* Effect.forEach(Array.dedupe(sizes), (size) => Effect.flatMap(png(icon, { ...rendition, frame: frame(size) }), (bytes) => Effect.fromResult(Png.decode(bytes, icon.select().subject))), { concurrency: 'unbounded' });
        return Ico.make({ images });
    });

    static readonly decode = Effect.fn('Ico.decode')(function* (bytes: Uint8Array, subject: string = 'ico') {
        const malformed = IconographyError.from({ _tag: 'Malformed', format: 'ico' }, subject);
        const entries = yield* Effect.try({ try: () => Directory.decode(bytes), catch: malformed }).pipe(
            Effect.filterOrFail(
                (held) => held.every(({ size, offset }) => offset + size <= bytes.byteLength),
                () => malformed(),
            ),
        );
        const images = yield* Effect.forEach(entries, ({ size, offset }) => {
            const image = bytes.slice(offset, offset + size);
            return Effect.flatMap(hasPngSignature(image) ? Effect.succeed(image) : bitmap(image, subject), (png) => Effect.fromResult(Png.decode(png, subject)));
        });
        return yield* Effect.mapError(Ico.makeEffect({ images }), malformed);
    });

    encode(): Uint8Array {
        const start = Directory.encode([]).byteLength + Entry.fixedSize * this.images.length;
        const [, entries] = Array.mapAccum(this.images, start, (offset, { bytes, ...image }) => [offset + bytes.byteLength, { ...Struct.pick(image, ['width', 'height', 'colorCount', 'bitCount']), reserved: 0, planes: 1, size: bytes.byteLength, offset }] as const);
        return Bytes.concat([new Uint8Array(Directory.encode(entries)), ...this.images.map(Struct.get('bytes'))]);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const channelBits = Match.type<number>().pipe(
    Match.when(16, () => 5),
    Match.whenOr(1, 2, 4, 8, 24, 32, () => 8),
    Match.option,
);

const bitmap = Effect.fnUntraced(function* (data: Uint8Array, subject: string) {
    const malformed = IconographyError.from({ _tag: 'Malformed', format: 'bmp' }, subject);
    const { headerSize, width, rawHeight, bitCount, compression, colorsUsed } = yield* Effect.try({ try: () => DibHeader.decode(data), catch: malformed });
    const bits = yield* Effect.fromOption(compression === 0 ? channelBits(bitCount) : Option.none(), IconographyError.from({ _tag: 'Unsupported', format: 'bmp', variant: compression === 0 ? `${bitCount} bpp` : `compression ${compression}` }, subject));
    const height = Math.abs(rawHeight) / 2;
    const indexed = bitCount <= 8;
    const colors = colorsUsed > 0 || !indexed ? colorsUsed : 2 ** bitCount;
    const stride = (bitsPerPixel: number) => Math.ceil((width * bitsPerPixel) / 32) * 4;
    const pixelsAt = headerSize + colors * Dword.fixedSize;
    const maskAt = pixelsAt + stride(bitCount) * height;
    yield* maskAt > data.byteLength ? malformed() : Effect.void;
    const bitsAt = (start: number, count: number) => ((data[start >>> 3] ?? 0) >>> (8 - count - (start & 7))) & (2 ** count - 1);
    const littleEndian = (start: number, count: number) => Number.sumAll(Array.makeBy(count, (index) => (data[start + index] ?? 0) * 256 ** index));
    const swatch = (index: number) => (index < colors ? Option.some(littleEndian(headerSize + index * Dword.fixedSize, Dword.fixedSize)) : Option.none());
    const channel = (color: number, place: number) => Math.round((((color >>> (place * bits)) & (2 ** bits - 1)) * 255) / (2 ** bits - 1));
    const pixels = yield* Effect.fromOption(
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
