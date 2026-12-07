import { Endian, type FixedSizeCodec, type ReadonlyUint8Array, addCodecSizePrefix, getArrayCodec, getBytesCodec, getI16Codec, getU16Codec, getU32Codec, transformCodec } from '@solana/codecs';
import { Array } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const UTF16_BE_DECODER = new TextDecoder('utf-16be');
const U16_BE = getU16Codec({ endian: Endian.Big });
const I16_BE = getI16Codec({ endian: Endian.Big });
const U32_BE = getU32Codec({ endian: Endian.Big });
const Utf16UnitsBodyCodec = getArrayCodec(U16_BE, { size: 'remainder' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const utf16UnitAt = (text: string, index: number): number => {
    const cp = text.codePointAt(index) ?? 0;
    return cp > 0xff_ff ? 0xd8_00 + ((cp - 0x1_00_00) >> 10) : cp;
};

const encodeZ = (text: string) => new Uint8Array(Utf16UnitsBodyCodec.encode([...Array.makeBy(text.length, (index) => utf16UnitAt(text, index)), 0]));
const decodeZ = (bytes: ReadonlyUint8Array) => UTF16_BE_DECODER.decode(bytes).replace(/\0$/u, '');

const prefixedZCodec = (prefix: FixedSizeCodec<number>) =>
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

const Utf16Be = { u16: U16_BE, i16: I16_BE, u32: U32_BE, prefixedZCodec } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Utf16Be };
