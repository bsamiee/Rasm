import { Bytes, Effect } from 'effect';
import sharp from 'sharp';
import { IconographyError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PNG_SIGNATURE = Uint8Array.fromHex('89504e470d0a1a0a');
const PNG_IEND = Uint8Array.fromHex('0000000049454e44ae426082');

// --- [OPERATIONS] ----------------------------------------------------------------------

const readPng = Effect.fnUntraced(function* (bytes: Uint8Array, container: 'ico' | 'icns', subject: string) {
    if (bytes.byteLength < PNG_SIGNATURE.byteLength) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: `truncated ${container} entry` }, subject)();
    }
    if (!Bytes.Equivalence(bytes.subarray(0, PNG_SIGNATURE.byteLength), PNG_SIGNATURE)) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: `${container} entry must be png` }, subject)();
    }
    if (bytes.byteLength < PNG_SIGNATURE.byteLength + PNG_IEND.byteLength || !Bytes.Equivalence(bytes.subarray(-PNG_IEND.byteLength), PNG_IEND)) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'incomplete png stream' }, subject)();
    }
    const fail = IconographyError.of({ _tag: 'Unreadable', detail: 'invalid png stream' }, subject);
    const meta = yield* Effect.tryPromise({ try: () => sharp(bytes, { failOn: 'error' }).metadata(), catch: fail });
    yield* Effect.tryPromise({ try: () => sharp(bytes, { failOn: 'error' }).raw().toBuffer(), catch: fail });
    if (meta.format !== 'png' || meta.width <= 0 || meta.height <= 0 || meta.bitsPerSample === undefined) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'invalid png header' }, subject)();
    }
    return {
        width: meta.width,
        height: meta.height,
        bitCount: meta.isPalette ? meta.bitsPerSample : meta.bitsPerSample * meta.channels,
        colorCount: meta.isPalette && meta.bitsPerSample < 8 ? 1 << meta.bitsPerSample : 0,
    } as const;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readPng };
