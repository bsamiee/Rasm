import { addCodecSizePrefix, combineCodec, createDecoderThatConsumesEntireByteArray, Endian, fixCodecSize, getArrayCodec, getBytesCodec, getConstantCodec, getHiddenPrefixCodec, getStructCodec, getU32Codec, getUtf8Encoder, type ReadonlyUint8Array, transformCodec } from '@solana/codecs';
import { Array, Bytes, Effect, Option, Schema, String, Struct } from 'effect';
import { IconographyError } from '#/error';
import { Frame } from '#/frame';
import { Icon } from '#/icon';
import type { Master } from '#/master';
import type { Palette } from '#/palette';
import { readPng } from '#/png';
import { Renderer } from '#/renderer';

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
const TOC_TAG = 'TOC ';
const VERSION_TAG = 'icnV';
const HEADER_SIZE = 8;
const MAX_UINT32 = 0xff_ff_ff_ff;

// --- [MODELS] --------------------------------------------------------------------------

const IcnsType = Schema.Literals(Struct.keys(OSTYPES));
const isIcnsType = Schema.is(IcnsType);
const decodeIcnsType = Schema.decodeUnknownOption(IcnsType);
const U32_BE = getU32Codec({ endian: Endian.Big });
const FOURCC = fixCodecSize(getBytesCodec(), 4);
const encodeTag = getUtf8Encoder();
const ChunkLength = transformCodec(
    U32_BE,
    (payloadSize: number) => payloadSize + HEADER_SIZE,
    (chunkLength: number) => {
        if (chunkLength < HEADER_SIZE) {
            throw new RangeError('chunk length smaller than header');
        }
        return chunkLength - HEADER_SIZE;
    },
);
const IcnsChunk = getStructCodec([
    ['tag', FOURCC],
    ['payload', addCodecSizePrefix(getBytesCodec(), ChunkLength)],
]);
const RawIcnsFile = getHiddenPrefixCodec(addCodecSizePrefix(getArrayCodec(IcnsChunk, { size: 'remainder' }), ChunkLength), [getConstantCodec(Uint8Array.fromHex('69636e73'))]);
const IcnsFile = combineCodec(RawIcnsFile, createDecoderThatConsumesEntireByteArray(RawIcnsFile));
const RawTocEntries = getArrayCodec(
    getStructCodec([
        ['tag', FOURCC],
        ['length', U32_BE],
    ]),
    { size: 'remainder' },
);
const TocEntries = combineCodec(RawTocEntries, createDecoderThatConsumesEntireByteArray(RawTocEntries));

// --- [OPERATIONS] ----------------------------------------------------------------------

const labelOf = (subject?: string, fallback: Option.Option<string> = Option.none()) =>
    Option.fromUndefinedOr(subject?.trim()).pipe(
        Option.filter(String.isNonEmpty),
        Option.orElse(() => fallback),
        Option.getOrElse(() => 'icns'),
    );

const toUint8Array = (bytes: ReadonlyUint8Array) => new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength);

const decodePrintableTag = (bytes: ReadonlyUint8Array): Option.Option<string> => (bytes.length === 4 && bytes.every((byte) => byte >= 0x20 && byte <= 0x7e) ? Option.some(globalThis.String.fromCodePoint(...bytes)) : Option.none());

const formatTagBytes = (bytes: ReadonlyUint8Array) => Option.match(decodePrintableTag(bytes), { onSome: (text) => `'${text}'`, onNone: () => `0x${toUint8Array(bytes).toHex()}` });

const formatTagValue = (value: unknown) => (typeof value === 'string' ? formatTagBytes(encodeTag.encode(value)) : globalThis.String(value));

const verifyIcnsPng = Effect.fnUntraced(function* (png: Uint8Array, expectedSize: number, subject: string) {
    const { width, height } = yield* readPng(png, 'icns', subject);
    if (width !== expectedSize || height !== expectedSize) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: `icns entry ${width}x${height} does not match ${expectedSize}x${expectedSize}` }, subject)();
    }
});

const parseToc = Effect.fnUntraced(function* (payload: ReadonlyUint8Array, hasToc: boolean, index: number, label: string) {
    if (hasToc || index !== 0 || payload.byteLength === 0) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'invalid icns toc chunk' }, label)();
    }
    const entries = yield* Effect.try({
        try: () => TocEntries.decode(payload),
        catch: IconographyError.of({ _tag: 'Unreadable', detail: 'invalid icns toc chunk' }, label),
    });
    if (entries.some(({ length }) => length < HEADER_SIZE)) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'invalid icns toc chunk' }, label)();
    }
    return entries;
});

const verifyVersionChunk = (payload: ReadonlyUint8Array, sawVersion: boolean, label: string) => (sawVersion || payload.byteLength !== 4 ? IconographyError.of({ _tag: 'Unreadable', detail: 'invalid icns version chunk' }, label)() : Effect.void);

const classifyChunks = Effect.fnUntraced(function* (rawChunks: readonly { readonly tag: ReadonlyUint8Array; readonly payload: ReadonlyUint8Array }[], label: string) {
    const chunks: { readonly type: keyof typeof OSTYPES; readonly size: number; readonly png: Uint8Array }[] = [];
    const seen = new Set<string>();
    let toc: Option.Option<readonly { readonly tag: ReadonlyUint8Array; readonly length: number }[]> = Option.none();
    let sawVersion = false;
    for (const [index, { tag, payload }] of rawChunks.entries()) {
        const printable = Option.getOrUndefined(decodePrintableTag(tag));
        if (printable === TOC_TAG) {
            toc = Option.some(yield* parseToc(payload, Option.isSome(toc), index, label));
        } else if (printable === VERSION_TAG) {
            yield* verifyVersionChunk(payload, sawVersion, label);
            sawVersion = true;
        } else if (printable === undefined || !isIcnsType(printable)) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: `unsupported icns chunk ${formatTagBytes(tag)}` }, label)();
        } else if (seen.has(printable)) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: `duplicate icns chunk ${formatTagBytes(tag)}` }, label)();
        } else {
            seen.add(printable);
            chunks.push({ type: printable, size: OSTYPES[printable], png: toUint8Array(payload) });
        }
    }
    return { toc, chunks };
});

const tocMatches = (toc: readonly { readonly tag: ReadonlyUint8Array; readonly length: number }[], chunks: readonly { readonly type: keyof typeof OSTYPES; readonly png: Uint8Array }[]) =>
    toc.length === chunks.length &&
    toc.every((entry, index) => {
        const chunk = chunks[index];
        return chunk !== undefined && Bytes.Equivalence(toUint8Array(entry.tag), toUint8Array(encodeTag.encode(chunk.type))) && entry.length === chunk.png.byteLength + HEADER_SIZE;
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
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: `unknown icns type ${formatTagValue(type)}` }, label)();
        }
        if (seen.has(type)) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: `duplicate icns type ${formatTagValue(type)}` }, label)();
        }
        seen.add(type);
        const chunkLength = HEADER_SIZE + png.byteLength;
        if (chunkLength > MAX_UINT32) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: `icns entry ${formatTagValue(type)} exceeds 4 GiB limit` }, label)();
        }
        total += chunkLength;
    }
    if (total > MAX_UINT32) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: 'icns exceeds 4 GiB limit' }, label)();
    }
    yield* Effect.forEach(entries, ({ type, png }) => verifyIcnsPng(png, OSTYPES[type], label), { concurrency: 'unbounded' });
    const chunks = entries.map(({ type, png }) => ({ tag: encodeTag.encode(type), payload: png }));
    const output = new Uint8Array(total);
    IcnsFile.write(chunks, output, 0);
    return output;
});

const decode = Effect.fn('Icns.decode')(function* (bytes: Uint8Array, subject?: string) {
    const label = labelOf(subject);
    const rawChunks = yield* Effect.try({
        try: () => IcnsFile.decode(bytes),
        catch: IconographyError.of({ _tag: 'Unreadable', detail: 'invalid icns container' }, label),
    });
    const { toc, chunks } = yield* classifyChunks(rawChunks, label);
    if (Option.isSome(toc) && !tocMatches(toc.value, chunks)) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'icns toc mismatch' }, label)();
    }
    if (!Array.isReadonlyArrayNonEmpty(chunks)) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'icns contains no icon chunks' }, label)();
    }
    return yield* Effect.forEach(chunks, (chunk) => verifyIcnsPng(chunk.png, chunk.size, label).pipe(Effect.as(chunk)), { concurrency: 'unbounded' });
});

const frameProducesSize = (source: Master | Icon, size: number, dpi: number | undefined) =>
    Frame.match({
        Contain: ({ width, height }) => width === size && height === size,
        OpticalPad: ({ width }) => width === size,
        PixelGrid: (frame) => {
            if (frame.width !== size) {
                return false;
            }
            if (dpi !== undefined) {
                return true;
            }
            const target = Frame.viewport(frame, Icon.resolve(source, size).size).size;
            return Math.round(target.width) === size && Math.round(target.height) === size;
        },
        Intrinsic: (frame) => {
            if (dpi !== undefined) {
                return true;
            }
            const target = Frame.viewport(frame, Icon.resolve(source).size).size;
            return Math.round(target.width) === size && Math.round(target.height) === size;
        },
    });

const resolveFramePlan = (source: Master | Icon, size: number, customFrame: ((size: number) => typeof Frame.Type) | undefined, dpi: number | undefined, subject: string) =>
    Effect.try({
        try: () => customFrame?.(size) ?? Frame.square(Icon.resolve(source, size), size),
        catch: IconographyError.of({ _tag: 'Unsupported', detail: `invalid icns frame for ${size}px` }, subject),
    }).pipe(
        Effect.filterOrFail(frameProducesSize(source, size, dpi), () => IconographyError.of({ _tag: 'Unsupported', detail: `icns frame does not produce ${size}x${size}` }, subject)()),
        Effect.map((frame) => ({ size, frame })),
    );

const renderFramePlan = (renderer: Renderer['Service'], source: Master | Icon, options?: { readonly palette?: Palette; readonly dpi?: number }) =>
    Effect.fnUntraced(function* ({ size, frame }: { readonly size: number; readonly frame: typeof Frame.Type }) {
        const png = yield* renderer.png(source, {
            ...(options?.palette === undefined ? {} : { palette: options.palette }),
            ...(options?.dpi === undefined ? {} : { dpi: options.dpi }),
            frame,
        });
        return [size, png] as const;
    });

const entryForType = (bySize: ReadonlyMap<number, Uint8Array>) => (type: keyof typeof OSTYPES) =>
    Effect.fromNullishOr(bySize.get(OSTYPES[type])).pipe(
        Effect.orDie,
        Effect.map((png) => ({ type, png })),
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
    const subject = labelOf(options?.subject, Icon.resolve(source).baseDir);
    const requested = options?.types ?? DEFAULT_TYPES;
    if (requested.length === 0) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: 'icns requires at least one type' }, subject)();
    }
    const invalidType = requested.find((type) => Option.isNone(decodeIcnsType(type)));
    if (invalidType !== undefined) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: `unknown icns type ${formatTagValue(invalidType)}` }, subject)();
    }
    const types = Array.dedupe(requested);
    const uniqueSizes = Array.dedupe(types.map((type) => OSTYPES[type]));
    const framePlans = yield* Effect.forEach(uniqueSizes, (size) => resolveFramePlan(source, size, options?.frame, options?.dpi, subject));
    const renderedPairs = yield* Effect.forEach(framePlans, renderFramePlan(renderer, source, options), { concurrency: 'unbounded' });
    const entries = yield* Effect.forEach(types, entryForType(new Map(renderedPairs)));
    return yield* encode(entries, subject);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Icns = {
    types: OSTYPES,
    encode,
    decode,
    render,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Icns };
