import { Bytes, Effect } from 'effect';
import { decode, hasPngSignature } from 'fast-png';
import { IconographyError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PNG_SIGNATURE_LENGTH = 8;
const PNG_IEND = Uint8Array.fromHex('0000000049454e44ae426082');

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* (bytes: Uint8Array, container: 'ico' | 'icns', subject: string, checkDimensions: (width: number, height: number) => Effect.Effect<void, IconographyError>) {
    yield* Effect.succeed(bytes).pipe(
        Effect.filterOrFail((data) => data.byteLength >= PNG_SIGNATURE_LENGTH, IconographyError.of({ _tag: 'Unreadable', detail: `truncated ${container} entry` }, subject)),
        Effect.filterOrFail(hasPngSignature, IconographyError.of({ _tag: 'Unsupported', detail: `${container} entry must be png` }, subject)),
        Effect.filterOrFail((data) => Bytes.Equivalence(data.subarray(-PNG_IEND.byteLength), PNG_IEND), IconographyError.of({ _tag: 'Unreadable', detail: 'incomplete png stream' }, subject)),
    );
    const decoded = yield* Effect.try({
        try: () => decode(bytes, { checkCrc: true }),
        catch: IconographyError.of({ _tag: 'Unreadable', detail: 'invalid png stream' }, subject),
    }).pipe(Effect.filterOrFail(({ width, height }) => width > 0 && height > 0, IconographyError.of({ _tag: 'Unreadable', detail: 'invalid png header' }, subject)));
    yield* checkDimensions(decoded.width, decoded.height);
    const depth: number = decoded.depth;
    return { width: decoded.width, height: decoded.height, depth, channels: decoded.channels, indexed: decoded.palette !== undefined } as const;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Png = { read } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Png };
