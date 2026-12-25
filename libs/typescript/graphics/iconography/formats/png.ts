import { Length } from '@rasm/vector/primitives/length';
import { addDecoderSizePrefix, Endian, getArrayDecoder, getBytesDecoder, getConstantDecoder, getHiddenPrefixDecoder, getTupleDecoder, getU8Decoder, getU32Codec, transformDecoder } from '@solana/codecs';
import { Bytes, Result, Schema } from 'effect';
import { Crc32 } from 'effect/encoding';
import { IconographyError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const CHANNELS: Readonly<Record<number, number>> = { 0: 1, 2: 3, 3: 1, 4: 2, 6: 4 };
const INDEXED = 3;

// --- [TYPES] ---------------------------------------------------------------------------

const Dword = getU32Codec({ endian: Endian.Big });
const Header = getHiddenPrefixDecoder(getTupleDecoder([Dword, Dword, getU8Decoder(), getU8Decoder()]), [getConstantDecoder(Uint8Array.fromHex('89504e470d0a1a0a0000000d49484452'))]);
const HEADER_END = Header.fixedSize + 3 + Dword.fixedSize;
const ChunkData = addDecoderSizePrefix(
    getBytesDecoder(),
    transformDecoder(Dword, (payload) => Dword.fixedSize + payload),
);
const Chunks = getHiddenPrefixDecoder(getArrayDecoder(getTupleDecoder([ChunkData, Dword]), { size: 'remainder' }), [getConstantDecoder(Uint8Array.fromHex('89504e470d0a1a0a'))]);

class Png extends Schema.Class<Png, { readonly brand: unique symbol }>('Png')({ bytes: Schema.Uint8Array, width: Schema.Natural, height: Schema.Natural, bitCount: Schema.Natural, colorCount: Schema.Natural }) {
    static readonly atDensity = (png: Uint8Array, dpi: number): Uint8Array => {
        const perMeter = Dword.encode(Math.round((1000 * dpi) / Length.to({ _tag: 'Absolute', value: 1, unit: 'in' }, 'mm')));
        const density = Bytes.concat([new TextEncoder().encode('pHYs'), new Uint8Array(perMeter), new Uint8Array(perMeter), Uint8Array.of(1)]);
        const chunk = [Dword.encode(density.length - Dword.fixedSize), density, Dword.encode(Crc32.compute(density))].map((part) => new Uint8Array(part));
        return Bytes.concat([png.subarray(0, HEADER_END), ...chunk, png.subarray(HEADER_END)]);
    };

    static readonly decode = (bytes: Uint8Array, subject: string = 'png'): Result.Result<Png, IconographyError> => {
        const malformed = IconographyError.from({ _tag: 'Malformed', format: 'png' }, subject);
        const chunks = Result.try({ try: () => Chunks.decode(bytes).map(([typed, checksum]) => ({ typed: new Uint8Array(typed), checksum })), catch: malformed }).pipe(
            Result.filterOrFail(
                (entries) => entries.every(({ typed, checksum }) => Crc32.compute(typed) === checksum) && /IDAT .*IEND$/v.test(entries.map(({ typed }) => String.fromCharCode(...typed.subarray(0, Dword.fixedSize))).join(' ')),
                () => malformed(),
            ),
        );
        const image = () => {
            const [width, height, depth, colorType] = Header.decode(bytes);
            return Png.make({ bytes, width, height, bitCount: depth * (CHANNELS[colorType] ?? Number.NaN), colorCount: colorType === INDEXED ? 2 ** depth : 0 });
        };
        return Result.flatMap(chunks, () => Result.try({ try: image, catch: malformed }));
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Png };
