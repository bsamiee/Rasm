import { crc32 } from 'node:zlib';
import { Array, Effect, Option, Result, Schema, String } from 'effect';
import { IconographyError } from '#/error';
import { Frame } from '#/rendering/frame';
import type { Palette } from '#/rendering/palette';
import { Renderer } from '#/rendering/renderer';
import type { Icon } from '#/source/icon';
import { Master } from '#/source/master';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OSTYPES = {
    icp4: 16,
    icp5: 32,
    icp6: 64,
    ic07: 128,
    ic08: 256,
    ic09: 512,
    ic10: 1024,
    ic11: 32,
    ic12: 64,
    ic13: 256,
    ic14: 512,
} as const;
const DEFAULT_TYPES = ['icp4', 'ic11', 'icp5', 'ic12', 'ic07', 'ic13', 'ic08', 'ic14', 'ic09', 'ic10'] as const;
const ENCODER = new TextEncoder();
const ICNS_MAGIC = 0x69_63_6e_73;
const TOC_TAG = 'TOC ';
const VERSION_TAG = 'icnV';
const HEADER_SIZE = 8;
const PNG_SIGNATURE = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a] as const;
const IHDR_TAG = 0x49_48_44_52;
const PLTE_TAG = 0x50_4c_54_45;
const IDAT_TAG = 0x49_44_41_54;
const IEND_TAG = 0x49_45_4e_44;
const IHDR_LENGTH = 13;
const IHDR_END = 33;
const MAX_CHUNK_LENGTH = 0x7f_ff_ff_ff;
const MAX_UINT32 = 0xff_ff_ff_ff;
const PNG_COLOR_DEPTHS: ReadonlyMap<number, ReadonlySet<number>> = new Map([
    [0, new Set([1, 2, 4, 8, 16])],
    [2, new Set([8, 16])],
    [3, new Set([1, 2, 4, 8])],
    [4, new Set([8, 16])],
    [6, new Set([8, 16])],
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isMaster = Schema.is(Master);

const isIcnsType = (value: string): value is keyof typeof OSTYPES => Object.hasOwn(OSTYPES, value);

const isAsciiLetter = (byte: number) => (byte >= 0x41 && byte <= 0x5a) || (byte >= 0x61 && byte <= 0x7a);

const labelOf = (subject?: string, fallback: Option.Option<string> = Option.none()) =>
    Option.fromUndefinedOr(subject?.trim()).pipe(
        Option.filter(String.isNonEmpty),
        Option.orElse(() => fallback),
        Option.getOrElse(() => 'icns'),
    );

const formatTag = (value: unknown): string => {
    if (typeof value !== 'string') {
        return globalThis.String(value);
    }
    const bytes = Array.makeBy(value.length, (index) => value.codePointAt(index) ?? 0);
    if (bytes.length === 4 && bytes.every((byte) => byte >= 0x20 && byte <= 0x7e)) {
        return `'${value}'`;
    }
    return `0x${bytes.map((byte) => byte.toString(16).padStart(2, '0')).join('')}`;
};

const readTag = (bytes: Uint8Array, offset: number) => globalThis.String.fromCodePoint(bytes[offset] ?? 0, bytes[offset + 1] ?? 0, bytes[offset + 2] ?? 0, bytes[offset + 3] ?? 0);

const verifyPngHeader = (png: Uint8Array, view: DataView, expectedSize: number, subject: string): Result.Result<{ readonly colorType: number; readonly bitDepth: number }, IconographyError> => {
    if (png.byteLength < PNG_SIGNATURE.length) {
        return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'truncated icns entry' }, subject)());
    }
    if (!PNG_SIGNATURE.every((byte, index) => png[index] === byte)) {
        return Result.fail(IconographyError.of({ _tag: 'Unsupported', detail: 'icns entry must be png' }, subject)());
    }
    if (png.byteLength < IHDR_END) {
        return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'truncated png header' }, subject)());
    }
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
    const depths = PNG_COLOR_DEPTHS.get(colorType);
    if (depths === undefined || !depths.has(bitDepth) || compression !== 0 || filter !== 0 || interlace > 1) {
        return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'invalid png ihdr parameters' }, subject)());
    }
    if (width !== expectedSize || height !== expectedSize) {
        return Result.fail(IconographyError.of({ _tag: 'Unsupported', detail: `icns entry ${width}x${height} does not match ${expectedSize}x${expectedSize}` }, subject)());
    }
    return Result.succeed({ colorType, bitDepth });
};

const verifyPngChunks = (png: Uint8Array, view: DataView, colorType: number, bitDepth: number, subject: string): Result.Result<Uint8Array, IconographyError> => {
    let offset = IHDR_END;
    let idatState: 'before' | 'inside' | 'after' = 'before';
    let idatBytes = 0;
    let hasPlte = false;
    let sawIend = false;
    while (offset + 12 <= png.byteLength) {
        const length = view.getUint32(offset, false);
        const tag = view.getUint32(offset + 4, false);
        const next = offset + 12 + length;
        if (length > MAX_CHUNK_LENGTH || next > png.byteLength) {
            return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'truncated png chunk' }, subject)());
        }
        if (!png.subarray(offset + 4, offset + 8).every(isAsciiLetter)) {
            return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'invalid png chunk type' }, subject)());
        }
        if (crc32(png.subarray(offset + 4, next - 4)) !== view.getUint32(next - 4, false)) {
            return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'corrupt png chunk checksum' }, subject)());
        }
        if (tag === IHDR_TAG) {
            return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'duplicate png ihdr chunk' }, subject)());
        }
        if (tag === PLTE_TAG) {
            if (hasPlte || idatState !== 'before' || length === 0 || length % 3 !== 0 || (colorType === 3 && length > 3 * (1 << bitDepth))) {
                return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'invalid png plte chunk' }, subject)());
            }
            hasPlte = true;
        }
        if (tag === IDAT_TAG) {
            if (idatState === 'after') {
                return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'non-contiguous png idat chunks' }, subject)());
            }
            idatState = 'inside';
            idatBytes += length;
        } else if (idatState === 'inside') {
            idatState = 'after';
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
    if (idatBytes === 0 || !sawIend || offset !== png.byteLength || (colorType === 3 && !hasPlte)) {
        return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'incomplete png stream' }, subject)());
    }
    return Result.succeed(png);
};

const verifyPng = (png: Uint8Array, expectedSize: number, subject: string): Result.Result<Uint8Array, IconographyError> => {
    const view = new DataView(png.buffer, png.byteOffset, png.byteLength);
    return Result.flatMap(verifyPngHeader(png, view, expectedSize, subject), ({ colorType, bitDepth }) => verifyPngChunks(png, view, colorType, bitDepth, subject));
};

const encode = Effect.fn('Icns.encode')(function* (entries: readonly { readonly type: keyof typeof OSTYPES; readonly png: Uint8Array }[], subject?: string) {
    const label = labelOf(subject);
    if (entries.length === 0) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: 'icns requires at least one entry' }, label)();
    }
    const seen = new Set<string>();
    let total = HEADER_SIZE;
    for (const { type, png } of entries) {
        if (!isIcnsType(type)) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: `unknown icns type ${formatTag(type)}` }, label)();
        }
        if (seen.has(type)) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: `duplicate icns type ${formatTag(type)}` }, label)();
        }
        seen.add(type);
        yield* Effect.fromResult(verifyPng(png, OSTYPES[type], label));
        const chunkLength = HEADER_SIZE + png.byteLength;
        if (chunkLength > MAX_UINT32) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: `icns entry ${formatTag(type)} exceeds 4 GiB limit` }, label)();
        }
        total += chunkLength;
    }
    if (total > MAX_UINT32) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: 'icns exceeds 4 GiB limit' }, label)();
    }
    const output = new Uint8Array(total);
    const view = new DataView(output.buffer);
    view.setUint32(0, ICNS_MAGIC, false);
    view.setUint32(4, total, false);
    let offset = HEADER_SIZE;
    for (const { type, png } of entries) {
        const chunkLength = HEADER_SIZE + png.byteLength;
        output.set(ENCODER.encode(type), offset);
        view.setUint32(offset + 4, chunkLength, false);
        output.set(png, offset + HEADER_SIZE);
        offset += chunkLength;
    }
    return output;
});

const decode = Effect.fn('Icns.decode')(function* (bytes: Uint8Array, subject?: string) {
    const label = labelOf(subject);
    if (bytes.byteLength < HEADER_SIZE) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'truncated icns header' }, label)();
    }
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    if (view.getUint32(0, false) !== ICNS_MAGIC) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'invalid icns magic' }, label)();
    }
    const declaredLength = view.getUint32(4, false);
    if (declaredLength < HEADER_SIZE || declaredLength !== bytes.byteLength) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'icns length mismatch' }, label)();
    }
    const chunks: { readonly type: keyof typeof OSTYPES; readonly size: number; readonly offset: number; readonly length: number }[] = [];
    const seen = new Set<string>();
    let toc: Option.Option<readonly { readonly tag: string; readonly length: number }[]> = Option.none();
    let sawVersion = false;
    let offset = HEADER_SIZE;
    while (offset < declaredLength) {
        if (offset + HEADER_SIZE > declaredLength) {
            return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'truncated icns chunk header' }, label)();
        }
        const tag = readTag(bytes, offset);
        const chunkLength = view.getUint32(offset + 4, false);
        if (chunkLength < HEADER_SIZE || offset + chunkLength > declaredLength) {
            return yield* IconographyError.of({ _tag: 'Unreadable', detail: `invalid icns chunk ${formatTag(tag)} length` }, label)();
        }
        const payloadLength = chunkLength - HEADER_SIZE;
        if (tag === TOC_TAG) {
            if (Option.isSome(toc) || offset !== HEADER_SIZE || payloadLength === 0 || payloadLength % HEADER_SIZE !== 0) {
                return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'invalid icns toc chunk' }, label)();
            }
            const parsedToc: { readonly tag: string; readonly length: number }[] = [];
            for (let cursor = offset + HEADER_SIZE; cursor < offset + chunkLength; cursor += HEADER_SIZE) {
                const entryLength = view.getUint32(cursor + 4, false);
                if (entryLength < HEADER_SIZE) {
                    return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'invalid icns toc chunk' }, label)();
                }
                parsedToc.push({ tag: readTag(bytes, cursor), length: entryLength });
            }
            toc = Option.some(parsedToc);
        } else if (tag === VERSION_TAG) {
            if (sawVersion || payloadLength !== 4) {
                return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'invalid icns version chunk' }, label)();
            }
            sawVersion = true;
        } else {
            if (!isIcnsType(tag)) {
                return yield* IconographyError.of({ _tag: 'Unsupported', detail: `unsupported icns chunk ${formatTag(tag)}` }, label)();
            }
            if (seen.has(tag)) {
                return yield* IconographyError.of({ _tag: 'Unsupported', detail: `duplicate icns chunk ${formatTag(tag)}` }, label)();
            }
            seen.add(tag);
            chunks.push({ type: tag, size: OSTYPES[tag], offset: offset + HEADER_SIZE, length: payloadLength });
        }
        offset += chunkLength;
    }
    if (
        Option.isSome(toc) &&
        (toc.value.length !== chunks.length ||
            toc.value.some((entry, index) => {
                const chunk = chunks[index];
                return chunk === undefined || entry.tag !== chunk.type || entry.length !== chunk.length + HEADER_SIZE;
            }))
    ) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'icns toc mismatch' }, label)();
    }
    if (!Array.isReadonlyArrayNonEmpty(chunks)) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'icns contains no icon chunks' }, label)();
    }
    return yield* Effect.forEach(chunks, ({ type, size, offset: start, length }) => {
        const png = bytes.slice(start, start + length);
        return Effect.fromResult(verifyPng(png, size, label)).pipe(Effect.as({ type, size, png }));
    });
});

const defaultFrameFor = (source: Master | Icon, size: number) => {
    const selected = isMaster(source) ? source : source.select(size);
    return selected.size.width === selected.size.height ? Frame.cases.PixelGrid.make({ width: size }) : Frame.cases.Contain.make({ width: size, height: size });
};

const resolveFrame = (source: Master | Icon, size: number, customFrame: ((size: number) => typeof Frame.Type) | undefined, dpi: number | undefined, subject: string) =>
    Effect.try({
        try: () => (customFrame === undefined ? defaultFrameFor(source, size) : customFrame(size)),
        catch: IconographyError.of({ _tag: 'Unsupported', detail: `invalid icns frame for ${size}px` }, subject),
    }).pipe(
        Effect.filterOrFail(
            (frame) => {
                if (frame._tag === 'Contain') {
                    return frame.width === size && frame.height === size;
                }
                if (frame._tag === 'OpticalPad') {
                    return frame.width === size;
                }
                if (frame._tag === 'PixelGrid' && frame.width !== size) {
                    return false;
                }
                if (dpi !== undefined) {
                    return true;
                }
                const selected = isMaster(source) ? source : source.select(Option.getOrUndefined(Frame.selectWidth(frame)));
                const target = Frame.viewport(frame, selected.size).size;
                return Math.round(target.width) === size && Math.round(target.height) === size;
            },
            () => IconographyError.of({ _tag: 'Unsupported', detail: `icns frame does not produce ${size}x${size}` }, subject)(),
        ),
    );

const render = Effect.fn('Icns.render')(function* (
    source: Master | Icon,
    options?: {
        readonly types?: readonly (keyof typeof OSTYPES)[];
        readonly palette?: Palette;
        readonly frame?: (size: number) => typeof Frame.Type;
        readonly dpi?: number;
        readonly subject?: string;
    },
) {
    const renderer = yield* Renderer;
    const master = isMaster(source) ? source : source.largest;
    const subject = labelOf(options?.subject, master.baseDir);
    const requested = options?.types ?? DEFAULT_TYPES;
    if (requested.length === 0) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: 'icns requires at least one type' }, subject)();
    }
    for (const type of requested) {
        if (!isIcnsType(type)) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: `unknown icns type ${formatTag(type)}` }, subject)();
        }
    }
    const types = Array.dedupe(requested);
    const uniqueSizes = Array.dedupe(types.map((type) => OSTYPES[type]));
    const framePlans = yield* Effect.forEach(uniqueSizes, (size) => resolveFrame(source, size, options?.frame, options?.dpi, subject).pipe(Effect.map((frame) => ({ size, frame }))));
    const renderedPairs = yield* Effect.forEach(
        framePlans,
        ({ size, frame }) =>
            renderer
                .png(source, {
                    ...(options?.palette === undefined ? {} : { palette: options.palette }),
                    ...(options?.dpi === undefined ? {} : { dpi: options.dpi }),
                    frame,
                })
                .pipe(Effect.map((png) => [size, png] as const)),
        { concurrency: 'unbounded' },
    );
    const bySize = new Map(renderedPairs);
    const entries = yield* Effect.forEach(types, (type) =>
        Effect.fromNullishOr(bySize.get(OSTYPES[type])).pipe(
            Effect.orDie,
            Effect.map((png) => ({ type, png })),
        ),
    );
    return yield* encode(entries, subject);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Icns = {
    types: OSTYPES,
    defaultTypes: DEFAULT_TYPES,
    encode,
    decode,
    render,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Icns };
