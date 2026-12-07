import { addDecoderSizePrefix, createDecoderThatConsumesEntireByteArray, Endian, fixDecoderSize, getArrayDecoder, getBytesDecoder, getConstantDecoder, getHiddenPrefixDecoder, getTupleDecoder, getU32Decoder, transformDecoder } from '@solana/codecs';
import { Effect } from 'effect';
import { decode, hasPngSignature } from 'fast-png';
import { IconographyError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

const Png = transformDecoder(
    createDecoderThatConsumesEntireByteArray(
        getHiddenPrefixDecoder(
            getArrayDecoder(
                getTupleDecoder([
                    addDecoderSizePrefix(
                        getBytesDecoder(),
                        transformDecoder(getU32Decoder({ endian: Endian.Big }), (length: number) => length + 4),
                    ),
                    fixDecoderSize(getBytesDecoder(), 4),
                ]),
                { size: { __kind: 'sentinel', sentinel: Uint8Array.fromHex('0000000049454e44ae426082') } },
            ),
            [getConstantDecoder(Uint8Array.fromHex('89504e470d0a1a0a'))],
        ),
    ),
    (_, bytes) => decode(bytes, { checkCrc: true }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readPng = (bytes: Uint8Array, subject: string) =>
    Effect.try({
        try: () => Png.decode(bytes),
        catch: (cause) => IconographyError.of(hasPngSignature(bytes) ? { _tag: 'Unreadable', detail: 'invalid png stream' } : { _tag: 'Unsupported', detail: 'entry is not png' }, subject)(cause),
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { readPng };
