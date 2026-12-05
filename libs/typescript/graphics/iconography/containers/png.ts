import { Bytes, Effect } from 'effect';
import { decode, encode as encodePngBytes, hasPngSignature } from 'fast-png';
import { IconographyError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PNG_SIGNATURE_LENGTH = 8;
const PNG_IEND = Uint8Array.fromHex('0000000049454e44ae426082');

// --- [OPERATIONS] ----------------------------------------------------------------------

const hasSignature = (bytes: Uint8Array): boolean => hasPngSignature(bytes);

const read = Effect.fnUntraced(function* (bytes: Uint8Array, container: 'ico' | 'icns', subject: string, checkDimensions: (width: number, height: number) => Effect.Effect<void, IconographyError>) {
    if (bytes.byteLength < PNG_SIGNATURE_LENGTH) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: `truncated ${container} entry` }, subject)();
    }
    if (!hasPngSignature(bytes)) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: `${container} entry must be png` }, subject)();
    }
    if (!Bytes.Equivalence(bytes.subarray(-PNG_IEND.byteLength), PNG_IEND)) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'incomplete png stream' }, subject)();
    }
    const decoded = yield* Effect.try({
        try: () => decode(bytes, { checkCrc: true }),
        catch: IconographyError.of({ _tag: 'Unreadable', detail: 'invalid png stream' }, subject),
    });
    if (decoded.width <= 0 || decoded.height <= 0) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'invalid png header' }, subject)();
    }
    yield* checkDimensions(decoded.width, decoded.height);
    const depth: number = decoded.depth;
    return { width: decoded.width, height: decoded.height, depth, channels: decoded.channels, indexed: decoded.palette !== undefined } as const;
});

const encode = (width: number, height: number, rgba: Uint8Array): Uint8Array => encodePngBytes({ width, height, data: rgba, depth: 8, channels: 4 });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Png = { hasSignature, read, encode } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Png };
