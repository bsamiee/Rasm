import { Endian, type ReadonlyUint8Array, addCodecSizePrefix, getArrayCodec, getBytesCodec, getU16Codec, getU32Codec, transformCodec } from '@solana/codecs';
import { Array } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const UTF16_BE_DECODER = new TextDecoder('utf-16be');
const U16_BE = getU16Codec({ endian: Endian.Big });
const U32_BE = getU32Codec({ endian: Endian.Big });
const Utf16UnitsBodyCodec = getArrayCodec(U16_BE, { size: 'remainder' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeZ = (text: string) => new Uint8Array(Utf16UnitsBodyCodec.encode([...Array.makeBy(text.length, (index) => text.slice(index, index + 1).codePointAt(0) ?? 0), 0]));

const decodeZ = (bytes: ReadonlyUint8Array) => UTF16_BE_DECODER.decode(bytes).replace(/\0$/u, '');

const prefixedZCodec = (prefix: typeof U16_BE | typeof U32_BE) =>
    transformCodec(
        addCodecSizePrefix(
            getBytesCodec(),
            transformCodec(
                prefix,
                (byteLength: number) => byteLength / 2,
                (units) => units * 2,
            ),
        ),
        encodeZ,
        decodeZ,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Utf16Be = {
    u16: U16_BE,
    u32: U32_BE,
    prefixedZCodec,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Utf16Be };
