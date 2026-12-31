import { Length } from '@rasm/vector/primitives/length';
import { addCodecSizePrefix, Endian, getArrayCodec, getBytesCodec, getConstantCodec, getHiddenPrefixCodec, getHiddenPrefixDecoder, getTupleCodec, getTupleDecoder, getU8Decoder, getU32Codec, transformCodec } from '@solana/codecs';
import { Array, Bytes, Result, Schema } from 'effect';
import { Crc32 } from 'effect/encoding';
import { IconographyError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const CHANNELS: Readonly<Record<number, number>> = { 0: 1, 2: 3, 3: 1, 4: 2, 6: 4 };
const INDEXED = 3;

// --- [TYPES] ---------------------------------------------------------------------------

const Dword = getU32Codec({ endian: Endian.Big });
const Byte = getU8Decoder();
const Header = getHiddenPrefixDecoder(getTupleDecoder([Dword, Dword, Byte, Byte, Byte, Byte, Byte]), [getConstantCodec(new TextEncoder().encode('IHDR'))]);

const ChunkData = addCodecSizePrefix(
    getBytesCodec(),
    transformCodec(
        Dword,
        (length: number) => length - Dword.fixedSize,
        (payload) => Dword.fixedSize + payload,
    ),
);

const Chunks = getHiddenPrefixCodec(getArrayCodec(getTupleCodec([ChunkData, Dword]), { size: 'remainder' }), [getConstantCodec(Uint8Array.fromHex('89504e470d0a1a0a'))]);

class Png extends Schema.Class<Png, { readonly brand: unique symbol }>('Png')({ bytes: Schema.Uint8Array, width: Schema.Natural, height: Schema.Natural, bitCount: Schema.Natural, colorCount: Schema.Natural }) {
    static readonly decode = (bytes: Uint8Array, subject: string = 'png'): Result.Result<Png, IconographyError> => {
        const malformedError = IconographyError.from({ _tag: 'Malformed', format: 'png' }, subject);
        return Result.gen(function* () {
            const chunks = yield* Result.try({ try: () => Chunks.decode(bytes), catch: malformedError });
            const entries = yield* Array.isArrayNonEmpty(chunks) ? Result.succeed(chunks) : Result.fail(malformedError());
            const [header] = Array.headNonEmpty(entries);
            yield* header.length === Header.fixedSize && tag(Array.lastNonEmpty(entries)) === 'IEND' && entries.some((chunk) => tag(chunk) === 'IDAT') && entries.every(([data, checksum]) => Crc32.compute(new Uint8Array(data)) === checksum) ? Result.void : Result.fail(malformedError());
            return yield* Result.try({
                try: () => {
                    const [width, height, depth, colorType] = Header.decode(header);
                    return Png.make({ bytes, width, height, bitCount: depth * (CHANNELS[colorType] ?? Number.NaN), colorCount: colorType === INDEXED ? 2 ** depth : 0 });
                },
                catch: malformedError,
            });
        });
    };

    static readonly atDensity = (png: Uint8Array, dpi: number): Uint8Array => {
        const perMeter = Dword.encode(Math.round((1000 * dpi) / Length.of(1, 'in').to('mm')));
        const density = Bytes.concat([new TextEncoder().encode('pHYs'), new Uint8Array(perMeter), new Uint8Array(perMeter), Uint8Array.of(1)]);
        const chunks = Chunks.decode(png).filter((chunk) => tag(chunk) !== 'pHYs');
        return new Uint8Array(Chunks.encode(chunks.toSpliced(1, 0, [density, Crc32.compute(density)])));
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const tag = ([data]: ReturnType<typeof Chunks.decode>[number]): string => String.fromCharCode(...data.subarray(0, Dword.fixedSize));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Png };
