import { Endian, getConstantDecoder, getHiddenPrefixDecoder, getStructDecoder, getU8Decoder, getU32Decoder } from '@solana/codecs';
import { Result, Schema } from 'effect';
import { IconographyError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const CHANNELS = new Map([
    [0, 1],
    [2, 3],
    [3, 1],
    [4, 2],
    [6, 4],
]);
const INDEXED = 3;

// --- [TYPES] ---------------------------------------------------------------------------

const Header = getHiddenPrefixDecoder(
    getStructDecoder([
        ['width', getU32Decoder({ endian: Endian.Big })],
        ['height', getU32Decoder({ endian: Endian.Big })],
        ['depth', getU8Decoder()],
        ['colorType', getU8Decoder()],
    ]),
    [getConstantDecoder(Uint8Array.fromHex('89504e470d0a1a0a0000000d49484452'))],
);

class Png extends Schema.Class<Png, { readonly brand: unique symbol }>('Png')({ bytes: Schema.Uint8Array, width: Schema.Natural, height: Schema.Natural, bitCount: Schema.Natural, colorCount: Schema.Natural }) {
    static readonly decode = (bytes: Uint8Array, subject: string) =>
        Result.try({
            try: () => {
                const { width, height, depth, colorType } = Header.decode(bytes);
                return Png.make({ bytes, width, height, bitCount: depth * (CHANNELS.get(colorType) ?? Number.NaN), colorCount: colorType === INDEXED ? 2 ** depth : 0 });
            },
            catch: IconographyError.from({ _tag: 'Malformed', format: 'png' }, subject),
        });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Png };
