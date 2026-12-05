import { crc32 } from 'node:zlib';
import { Array, Effect, Option, Order, Result, Schema, String } from 'effect';
import { IconographyError } from '#/error';
import { Frame } from '#/rendering/frame';
import type { Palette } from '#/rendering/palette';
import { Renderer } from '#/rendering/renderer';
import type { Icon } from '#/source/icon';
import { Master } from '#/source/master';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_SIZES = [16, 32, 48] as const;
const PNG_SIGNATURE = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a] as const;
const IHDR_TAG = 0x49_48_44_52;
const IDAT_TAG = 0x49_44_41_54;
const IEND_TAG = 0x49_45_4e_44;
const IHDR_LENGTH = 13;
const IHDR_END = 33;
const HEADER_SIZE = 6;
const ENTRY_SIZE = 16;
const MAX_DIMENSION = 256;
const MAX_COUNT = 0xff_ff;
const MAX_CHUNK_LENGTH = 0x7f_ff_ff_ff;
const MAX_UINT32 = 0xff_ff_ff_ff;
const PNG_COLOR_SPEC: ReadonlyMap<number, { readonly channels: number; readonly depths: ReadonlySet<number> }> = new Map([
    [0, { channels: 1, depths: new Set([1, 2, 4, 8, 16]) }],
    [2, { channels: 3, depths: new Set([8, 16]) }],
    [3, { channels: 1, depths: new Set([1, 2, 4, 8]) }],
    [4, { channels: 2, depths: new Set([8, 16]) }],
    [6, { channels: 4, depths: new Set([8, 16]) }],
]);
const isMaster = Schema.is(Master);

// --- [OPERATIONS] ----------------------------------------------------------------------

const labelOf = (subject?: string) => Option.getOrElse(Option.filter(Option.fromUndefinedOr(subject?.trim()), String.isNonEmpty), () => 'ico');

const readPng = (png: Uint8Array, subject: string): Result.Result<{ readonly width: number; readonly height: number; readonly bitCount: number; readonly colorCount: number; readonly png: Uint8Array }, IconographyError> => {
    if (png.byteLength < PNG_SIGNATURE.length) {
        return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'truncated ico entry' }, subject)());
    }
    if (!PNG_SIGNATURE.every((byte, index) => png[index] === byte)) {
        return Result.fail(IconographyError.of({ _tag: 'Unsupported', detail: 'ico entry must be png' }, subject)());
    }
    if (png.byteLength < IHDR_END) {
        return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'truncated png header' }, subject)());
    }
    const view = new DataView(png.buffer, png.byteOffset, png.byteLength);
    if (view.getUint32(8, false) !== IHDR_LENGTH || view.getUint32(12, false) !== IHDR_TAG) {
        return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'missing png ihdr chunk' }, subject)());
    }
    if (crc32(png.subarray(12, 29)) !== view.getUint32(29, false)) {
        return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'corrupt png ihdr checksum' }, subject)());
    }
    const width = view.getUint32(16, false);
    const height = view.getUint32(20, false);
    const bitDepth = view.getUint8(24);
    const colorType = view.getUint8(25);
    const compression = view.getUint8(26);
    const filter = view.getUint8(27);
    const interlace = view.getUint8(28);
    const spec = PNG_COLOR_SPEC.get(colorType);
    if (spec === undefined || !spec.depths.has(bitDepth) || compression !== 0 || filter !== 0 || interlace > 1) {
        return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'invalid png ihdr parameters' }, subject)());
    }
    if (width < 1 || width > MAX_DIMENSION || height < 1 || height > MAX_DIMENSION) {
        return Result.fail(IconographyError.of({ _tag: 'Unsupported', detail: `ico entry ${width}x${height} outside 1..${MAX_DIMENSION}` }, subject)());
    }
    let offset = IHDR_END;
    let hasIdat = false;
    let sawIend = false;
    while (offset + 12 <= png.byteLength) {
        const length = view.getUint32(offset, false);
        const tag = view.getUint32(offset + 4, false);
        const next = offset + 12 + length;
        if (length > MAX_CHUNK_LENGTH || next > png.byteLength) {
            return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'truncated png chunk' }, subject)());
        }
        if (tag === IDAT_TAG) {
            hasIdat = true;
        }
        offset = next;
        if (tag === IEND_TAG) {
            if (length !== 0) {
                return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'invalid png iend chunk' }, subject)());
            }
            sawIend = true;
            break;
        }
    }
    if (!hasIdat || !sawIend || offset !== png.byteLength) {
        return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'incomplete png stream' }, subject)());
    }
    return Result.succeed({
        width,
        height,
        bitCount: bitDepth * spec.channels,
        colorCount: colorType === 3 && bitDepth < 8 ? 1 << bitDepth : 0,
        png,
    });
};

const encode = Effect.fn('Ico.encode')(function* (images: readonly Uint8Array[], subject?: string) {
    const label = labelOf(subject);
    if (images.length === 0) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: 'ico requires at least one image' }, label)();
    }
    if (images.length > MAX_COUNT) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: `ico entry count ${images.length} exceeds ${MAX_COUNT}` }, label)();
    }
    const parsed = yield* Effect.forEach(images, (png) => Effect.fromResult(readPng(png, label)));
    const seen = new Set<string>();
    let total = HEADER_SIZE + ENTRY_SIZE * parsed.length;
    for (const { width, height, png } of parsed) {
        const key = `${width}x${height}`;
        if (seen.has(key)) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: `duplicate ico entry ${key}` }, label)();
        }
        seen.add(key);
        total += png.byteLength;
    }
    if (total > MAX_UINT32) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: 'ico exceeds 4 GiB limit' }, label)();
    }
    const output = new Uint8Array(total);
    const view = new DataView(output.buffer);
    view.setUint16(0, 0, true);
    view.setUint16(2, 1, true);
    view.setUint16(4, parsed.length, true);
    let dataOffset = HEADER_SIZE + ENTRY_SIZE * parsed.length;
    for (const [index, { width, height, bitCount, colorCount, png }] of parsed.entries()) {
        const entryOffset = HEADER_SIZE + index * ENTRY_SIZE;
        view.setUint8(entryOffset, width === MAX_DIMENSION ? 0 : width);
        view.setUint8(entryOffset + 1, height === MAX_DIMENSION ? 0 : height);
        view.setUint8(entryOffset + 2, colorCount);
        view.setUint8(entryOffset + 3, 0);
        view.setUint16(entryOffset + 4, 1, true);
        view.setUint16(entryOffset + 6, bitCount, true);
        view.setUint32(entryOffset + 8, png.byteLength, true);
        view.setUint32(entryOffset + 12, dataOffset, true);
        output.set(png, dataOffset);
        dataOffset += png.byteLength;
    }
    return output;
});

const decode = Effect.fn('Ico.decode')(function* (bytes: Uint8Array, subject?: string) {
    const label = labelOf(subject);
    if (bytes.byteLength < HEADER_SIZE) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'truncated ico header' }, label)();
    }
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    const reserved = view.getUint16(0, true);
    const type = view.getUint16(2, true);
    const count = view.getUint16(4, true);
    if (reserved !== 0 || type !== 1 || count === 0) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'invalid ico header' }, label)();
    }
    const directoryEnd = HEADER_SIZE + count * ENTRY_SIZE;
    if (bytes.byteLength < directoryEnd) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'truncated ico directory' }, label)();
    }
    const headers = yield* Effect.forEach(
        Array.makeBy(count, (index) => index),
        (index) => {
            const entryOffset = HEADER_SIZE + index * ENTRY_SIZE;
            const rawWidth = view.getUint8(entryOffset);
            const rawHeight = view.getUint8(entryOffset + 1);
            const size = view.getUint32(entryOffset + 8, true);
            const offset = view.getUint32(entryOffset + 12, true);
            if (size === 0 || offset < directoryEnd || offset + size > bytes.byteLength) {
                return IconographyError.of({ _tag: 'Unreadable', detail: `invalid ico entry ${index} bounds` }, label)();
            }
            return Effect.succeed({
                index,
                expectedWidth: rawWidth === 0 ? MAX_DIMENSION : rawWidth,
                expectedHeight: rawHeight === 0 ? MAX_DIMENSION : rawHeight,
                size,
                offset,
            });
        },
    );
    const sortedSpans = Array.sortWith(headers, ({ offset }) => offset, Order.Number);
    for (const [left, right] of Array.window(sortedSpans, 2)) {
        if (right.offset < left.offset + left.size) {
            return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'overlapping ico entries' }, label)();
        }
    }
    const seen = new Set<string>();
    const entries = yield* Effect.forEach(headers, ({ index, expectedWidth, expectedHeight, size, offset }) => {
        const png = bytes.slice(offset, offset + size);
        return Effect.fromResult(readPng(png, label)).pipe(
            Effect.flatMap(({ width, height }) => {
                if (width !== expectedWidth || height !== expectedHeight) {
                    return IconographyError.of({ _tag: 'Unreadable', detail: `ico entry ${index} dimension mismatch` }, label)();
                }
                const key = `${width}x${height}`;
                if (seen.has(key)) {
                    return IconographyError.of({ _tag: 'Unsupported', detail: `duplicate ico entry ${key}` }, label)();
                }
                seen.add(key);
                return Effect.succeed({ width, height, png });
            }),
        );
    });
    return Array.isReadonlyArrayNonEmpty(entries) ? entries : yield* IconographyError.of({ _tag: 'Unreadable', detail: 'empty ico directory' }, label)();
});

const defaultFrameFor = (source: Master | Icon, size: number) => {
    const selected = isMaster(source) ? source : source.select(size);
    return selected.size.width === selected.size.height ? Frame.cases.PixelGrid.make({ width: size }) : Frame.cases.Contain.make({ width: size, height: size });
};

const render = Effect.fn('Ico.render')(function* (
    source: Master | Icon,
    options?: {
        readonly sizes?: readonly number[];
        readonly palette?: Palette;
        readonly frame?: (size: number) => typeof Frame.Type;
        readonly dpi?: number;
        readonly subject?: string;
    },
) {
    const renderer = yield* Renderer;
    const master = isMaster(source) ? source : source.largest;
    const subject = labelOf(options?.subject ?? Option.getOrUndefined(master.baseDir));
    const requested = options?.sizes ?? DEFAULT_SIZES;
    if (requested.length === 0) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: 'ico requires at least one size' }, subject)();
    }
    for (const size of requested) {
        if (!Number.isInteger(size) || size < 1 || size > MAX_DIMENSION) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: `ico size ${size} must be an integer in 1..${MAX_DIMENSION}` }, subject)();
        }
    }
    const frames = Array.dedupe(requested).map((size) => (options?.frame === undefined ? defaultFrameFor(source, size) : options.frame(size)));
    for (const frame of frames) {
        if (frame._tag !== 'Intrinsic' && (frame.width > MAX_DIMENSION || (frame._tag === 'Contain' && frame.height > MAX_DIMENSION))) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: `ico frame exceeds ${MAX_DIMENSION}px` }, subject)();
        }
    }
    const pngs = yield* Effect.forEach(
        frames,
        (frame) =>
            renderer.png(source, {
                ...(options?.palette === undefined ? {} : { palette: options.palette }),
                ...(options?.dpi === undefined ? {} : { dpi: options.dpi }),
                frame,
            }),
        { concurrency: 'unbounded' },
    );
    return yield* encode(pngs, subject);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Ico = {
    defaultSizes: DEFAULT_SIZES,
    encode,
    decode,
    render,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ico };
