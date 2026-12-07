import { Effect, Option, Stream } from 'effect';
import { decode, hasPngSignature } from 'fast-png';
import { IconographyError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PNG_SIGNATURE_LENGTH = 8;
const PNG_IEND_TYPE = 0x49_45_4e_44;
const MAX_CHUNK_LENGTH = 0x7f_ff_ff_ff;

// --- [OPERATIONS] ----------------------------------------------------------------------

const hasExactPngChunks = (bytes: Uint8Array): Effect.Effect<boolean> => {
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    return Stream.unfold(PNG_SIGNATURE_LENGTH, (offset) => {
        const inBounds = offset >= 0 && offset + 12 <= bytes.byteLength;
        const length = inBounds ? view.getUint32(offset, false) : -1;
        const next = inBounds && length <= MAX_CHUNK_LENGTH ? offset + 12 + length : -1;
        const valid = next > 0 && next <= bytes.byteLength;
        const isIend = valid && view.getUint32(offset + 4, false) === PNG_IEND_TYPE;
        return Effect.succeed(offset < 0 ? undefined : ([isIend && length === 0 && next === bytes.byteLength, valid && !isIend ? next : -1] as const));
    }).pipe(Stream.runLast, Effect.map(Option.getOrElse(() => false)));
};

const read = Effect.fnUntraced(function* (bytes: Uint8Array, container: 'ico' | 'icns', subject: string, checkDimensions: (width: number, height: number) => Effect.Effect<void, IconographyError>) {
    yield* IconographyError.ensure(bytes.byteLength >= PNG_SIGNATURE_LENGTH, { _tag: 'Unreadable', detail: `truncated ${container} entry` }, subject);
    yield* IconographyError.ensure(hasPngSignature(bytes), { _tag: 'Unsupported', detail: `${container} entry must be png` }, subject);
    yield* IconographyError.ensure(yield* hasExactPngChunks(bytes), { _tag: 'Unreadable', detail: 'incomplete png stream' }, subject);
    const decoded = yield* Effect.try({
        try: () => decode(bytes, { checkCrc: true }),
        catch: IconographyError.of({ _tag: 'Unreadable', detail: 'invalid png stream' }, subject),
    });
    yield* IconographyError.ensure(decoded.width > 0 && decoded.height > 0, { _tag: 'Unreadable', detail: 'invalid png header' }, subject);
    yield* checkDimensions(decoded.width, decoded.height);
    const depth: number = decoded.depth;
    return { width: decoded.width, height: decoded.height, depth, channels: decoded.channels, indexed: decoded.palette !== undefined } as const;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Png = { read } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Png };
