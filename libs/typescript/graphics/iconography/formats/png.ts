import { crc32 } from 'node:zlib';
import { Result } from 'effect';
import { IconographyError } from '#/error';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIGNATURE = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a] as const;
const TAGS = {
    header: 0x49_48_44_52,
    palette: 0x50_4c_54_45,
    data: 0x49_44_41_54,
    end: 0x49_45_4e_44,
} as const;
const WORD_SIZE = Uint32Array.BYTES_PER_ELEMENT;
const CHUNK_OVERHEAD = 3 * WORD_SIZE;
const MAX_CHUNK_LENGTH = 0x7f_ff_ff_ff;
const IHDR_LENGTH = 13;
const IHDR_TAG_OFFSET = SIGNATURE.length + WORD_SIZE;
const IHDR_DATA_OFFSET = IHDR_TAG_OFFSET + WORD_SIZE;
const IHDR_CRC_OFFSET = IHDR_DATA_OFFSET + IHDR_LENGTH;
const IHDR_END = IHDR_CRC_OFFSET + WORD_SIZE;
const INDEXED_COLOR = 3;
const COLOR_SPEC: ReadonlyMap<number, { readonly channels: number; readonly depths: ReadonlySet<number> }> = new Map([
    [0, { channels: 1, depths: new Set([1, 2, 4, 8, 16]) }],
    [2, { channels: 3, depths: new Set([8, 16]) }],
    [INDEXED_COLOR, { channels: 1, depths: new Set([1, 2, 4, 8]) }],
    [4, { channels: 2, depths: new Set([8, 16]) }],
    [6, { channels: 4, depths: new Set([8, 16]) }],
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const hasValidCrc = (bytes: Uint8Array, view: DataView, tagOffset: number, crcOffset: number) => crc32(bytes.subarray(tagOffset, crcOffset)) === view.getUint32(crcOffset);

const readHeader = (bytes: Uint8Array, container: 'ico' | 'icns', subject: string) => {
    if (bytes.byteLength < SIGNATURE.length) {
        return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: `truncated ${container} entry` }, subject)());
    }
    if (!SIGNATURE.every((byte, index) => bytes[index] === byte)) {
        return Result.fail(IconographyError.of({ _tag: 'Unsupported', detail: `${container} entry must be png` }, subject)());
    }
    if (bytes.byteLength < IHDR_END) {
        return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'truncated png header' }, subject)());
    }
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    if (view.getUint32(SIGNATURE.length) !== IHDR_LENGTH || view.getUint32(IHDR_TAG_OFFSET) !== TAGS.header) {
        return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'missing png ihdr chunk' }, subject)());
    }
    if (!hasValidCrc(bytes, view, IHDR_TAG_OFFSET, IHDR_CRC_OFFSET)) {
        return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'corrupt png ihdr checksum' }, subject)());
    }
    const width = view.getUint32(IHDR_DATA_OFFSET);
    const height = view.getUint32(IHDR_DATA_OFFSET + WORD_SIZE);
    const bitDepth = view.getUint8(IHDR_DATA_OFFSET + 8);
    const colorType = view.getUint8(IHDR_DATA_OFFSET + 9);
    const compression = view.getUint8(IHDR_DATA_OFFSET + 10);
    const filter = view.getUint8(IHDR_DATA_OFFSET + 11);
    const interlace = view.getUint8(IHDR_DATA_OFFSET + 12);
    const spec = COLOR_SPEC.get(colorType);
    if (spec === undefined || !spec.depths.has(bitDepth) || compression !== 0 || filter !== 0 || interlace > 1) {
        return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'invalid png ihdr parameters' }, subject)());
    }
    return Result.succeed({ width, height, bitDepth, indexed: colorType === INDEXED_COLOR, channels: spec.channels });
};

const isAsciiLetter = (byte: number) => (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a);

const checkIntegrity = (bytes: Uint8Array, view: DataView, tagOffset: number, crcOffset: number, subject: string): Result.Result<void, IconographyError> => {
    if (!bytes.subarray(tagOffset, tagOffset + WORD_SIZE).every(isAsciiLetter)) {
        return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'invalid png chunk type' }, subject)());
    }
    return hasValidCrc(bytes, view, tagOffset, crcOffset) ? Result.void : Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'corrupt png chunk checksum' }, subject)());
};

const scanChunks = (
    bytes: Uint8Array,
    subject: string,
    policy: {
        readonly inspect: (chunk: { readonly tag: number; readonly length: number; readonly checkIntegrity: () => Result.Result<void, IconographyError> }) => Result.Result<void, IconographyError>;
        readonly hasRequiredChunks: () => boolean;
    },
): Result.Result<void, IconographyError> => {
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    let offset = IHDR_END;
    while (offset + CHUNK_OVERHEAD <= bytes.byteLength) {
        const length = view.getUint32(offset);
        const tagOffset = offset + WORD_SIZE;
        const tag = view.getUint32(tagOffset);
        const next = offset + CHUNK_OVERHEAD + length;
        if (length > MAX_CHUNK_LENGTH || next > bytes.byteLength) {
            return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'truncated png chunk' }, subject)());
        }
        const inspected = policy.inspect({ tag, length, checkIntegrity: () => checkIntegrity(bytes, view, tagOffset, next - WORD_SIZE, subject) });
        if (Result.isFailure(inspected)) {
            return inspected;
        }
        if (tag === TAGS.end) {
            if (length !== 0) {
                return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'invalid png iend chunk' }, subject)());
            }
            if (next === bytes.byteLength && policy.hasRequiredChunks()) {
                return Result.void;
            }
            break;
        }
        offset = next;
    }
    return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'incomplete png stream' }, subject)());
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Png = { tags: TAGS, readHeader, scanChunks } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Png };
