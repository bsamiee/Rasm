import { Bytes, Effect, Record, Schema } from 'effect';
import sharp from 'sharp';
import { IconographyError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PNG_SIGNATURE = Uint8Array.fromHex('89504e470d0a1a0a');
const PNG_IEND = Uint8Array.fromHex('0000000049454e44ae426082');
const IHDR_BIT_DEPTH_OFFSET = PNG_SIGNATURE.byteLength + 4 * Uint32Array.BYTES_PER_ELEMENT;
const COLOR_TYPE = {
    Grayscale: 0,
    Truecolor: 2,
    Indexed: 3,
    GrayscaleAlpha: 4,
    TruecolorAlpha: 6,
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const isColorType = Schema.is(Schema.Literals(Record.values(COLOR_TYPE)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* (bytes: Uint8Array, container: 'ico' | 'icns', subject: string, checkDimensions: (width: number, height: number) => Effect.Effect<void, IconographyError>) {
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
    const image = yield* Effect.try({ try: () => sharp(bytes, { failOn: 'error' }), catch: fail });
    const { format, width, height } = yield* Effect.tryPromise({ try: () => image.metadata(), catch: fail });
    if (format !== 'png' || width <= 0 || height <= 0) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'invalid png header' }, subject)();
    }
    const header = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    const bitDepth = header.getUint8(IHDR_BIT_DEPTH_OFFSET);
    const colorType = header.getUint8(IHDR_BIT_DEPTH_OFFSET + 1);
    if (!isColorType(colorType)) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'invalid png header' }, subject)();
    }
    yield* checkDimensions(width, height);
    yield* Effect.tryPromise({ try: () => image.raw().toBuffer(), catch: fail });
    return { width, height, bitDepth, colorType } as const;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Png = { colorType: COLOR_TYPE, read } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Png };
