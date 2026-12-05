import { Array, Effect, Option, Result, Schema, String } from 'effect';
import { IconographyError } from '#/error';
import { Png } from '#/formats/png';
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
const MAX_UINT32 = 0xff_ff_ff_ff;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isMaster = Schema.is(Master);

const isIcnsType = (value: string): value is keyof typeof OSTYPES => Object.hasOwn(OSTYPES, value);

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

const verifyPng = (png: Uint8Array, expectedSize: number, subject: string): Result.Result<void, IconographyError> =>
    Result.gen(function* () {
        const { width, height, bitDepth, indexed } = yield* Png.readHeader(png, 'icns', subject);
        if (width !== expectedSize || height !== expectedSize) {
            return yield* Result.fail(IconographyError.of({ _tag: 'Unsupported', detail: `icns entry ${width}x${height} does not match ${expectedSize}x${expectedSize}` }, subject)());
        }
        let idatState: 'before' | 'inside' | 'after' = 'before';
        let idatBytes = 0;
        let hasPlte = false;
        yield* Png.scanChunks(png, subject, {
            inspect: ({ tag, length, checkIntegrity }) => {
                const integrity = checkIntegrity();
                if (Result.isFailure(integrity)) {
                    return integrity;
                }
                if (tag === Png.tags.header) {
                    return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'duplicate png ihdr chunk' }, subject)());
                }
                if (tag === Png.tags.palette) {
                    if (hasPlte || idatState !== 'before' || length === 0 || length % 3 !== 0 || (indexed && length > 3 * (1 << bitDepth))) {
                        return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'invalid png plte chunk' }, subject)());
                    }
                    hasPlte = true;
                }
                if (tag === Png.tags.data) {
                    if (idatState === 'after') {
                        return Result.fail(IconographyError.of({ _tag: 'Unreadable', detail: 'non-contiguous png idat chunks' }, subject)());
                    }
                    idatState = 'inside';
                    idatBytes += length;
                } else if (idatState === 'inside') {
                    idatState = 'after';
                }
                return Result.void;
            },
            hasRequiredChunks: () => idatBytes > 0 && (!indexed || hasPlte),
        });
    });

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
