import { addCodecSizePrefix, Endian, type FixedSizeCodec, getArrayCodec, getBytesCodec, getU16Codec, type ReadonlyUint8Array, transformCodec } from '@solana/codecs';
import { Array } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const UNITS = getArrayCodec(getU16Codec({ endian: Endian.Big }), { size: 'remainder' });

const UTF16 = new TextDecoder('utf-16be');

// --- [OPERATIONS] ----------------------------------------------------------------------

const adobeText = (length: FixedSizeCodec<number>) =>
    transformCodec(
        addCodecSizePrefix(
            getBytesCodec(),
            transformCodec(
                length,
                (bytes: number) => bytes / 2,
                (units: number) => units * 2,
            ),
        ),
        (text: string) => UNITS.encode(Array.makeBy(text.length + 1, (index) => (index < text.length ? text.charCodeAt(index) : 0))),
        (bytes: ReadonlyUint8Array) => UTF16.decode(bytes).replace(/\0$/v, ''),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { adobeText };
