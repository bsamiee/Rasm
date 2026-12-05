import { addCodecSizePrefix, combineCodec, createDecoderThatConsumesEntireByteArray, Endian, fixCodecSize, getArrayCodec, getBytesCodec, getConstantCodec, getHiddenPrefixCodec, getStructCodec, getU32Codec, getUtf8Encoder, type ReadonlyUint8Array, transformCodec } from '@solana/codecs';
import { Array, Cache, Effect, Formatter, Option, Predicate, Record, Result, Schema, String, Struct, pipe } from 'effect';
import { Png } from '#/containers/png';
import { IconographyError } from '#/error';
import { Frame } from '#/frame';
import { Icon } from '#/icon';
import type { Master } from '#/master';
import { Renderer } from '#/renderer';
import type { Theme } from '#/theme';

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
const HEADER_SIZE = 8;
const MAX_UINT32 = 0xff_ff_ff_ff;

// --- [MODELS] --------------------------------------------------------------------------

type IcnsType = keyof typeof OSTYPES;

const isIcnsType = Schema.is(Schema.Literals(Struct.keys(OSTYPES)));
const FOURCC = fixCodecSize(getBytesCodec(), 4);
const encodeTag = getUtf8Encoder();
const TOC_TAG = encodeTag.encode('TOC ');
const ChunkLength = transformCodec(
    getU32Codec({ endian: Endian.Big }),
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
        ['payloadSize', ChunkLength],
    ]),
    { size: 'remainder' },
);
const TocEntries = combineCodec(RawTocEntries, createDecoderThatConsumesEntireByteArray(RawTocEntries));

// --- [OPERATIONS] ----------------------------------------------------------------------

const labelOf = (subject?: string, fallback: Option.Option<string> = Option.none()): string => Option.getOrElse(Option.firstSomeOf([Option.filter(Option.fromUndefinedOr(subject?.trim()), String.isNonEmpty), fallback]), () => 'icns');

const decodePrintableTag = (bytes: ReadonlyUint8Array): Option.Option<string> => (bytes.length === 4 && bytes.every((byte) => byte >= 0x20 && byte <= 0x7e) ? Option.some(globalThis.String.fromCodePoint(...bytes)) : Option.none());

const formatTag = (value: unknown): string => {
    if (typeof value !== 'string' && !Predicate.isUint8Array(value)) {
        return Formatter.format(value);
    }
    const bytes = typeof value === 'string' ? encodeTag.encode(value) : value;
    return Option.match(decodePrintableTag(bytes), { onSome: (text) => `'${text}'`, onNone: () => `0x${bytes.toHex()}` });
};

const verifyIcnsPng = (png: Uint8Array, expectedSize: number, subject: string) =>
    Png.read(png, 'icns', subject, (width, height) => (width !== expectedSize || height !== expectedSize ? IconographyError.of({ _tag: 'Unsupported', detail: `icns entry ${width}x${height} does not match ${expectedSize}x${expectedSize}` }, subject)() : Effect.void));

const requireUniqueTypes = (types: readonly IcnsType[], detailKind: 'type' | 'chunk', label: string) =>
    pipe(
        types,
        Array.groupBy((type): string => type),
        Record.findFirst((group) => group.length > 1),
        Option.map(([duplicate]) => IconographyError.of({ _tag: 'Unsupported', detail: `duplicate icns ${detailKind} '${duplicate}'` }, label)()),
        Effect.transposeOption,
    );

const encode = Effect.fn('Icns.encode')(function* (entries: readonly { readonly type: IcnsType; readonly png: Uint8Array }[], subject?: string) {
    const label = labelOf(subject);
    if (entries.length === 0) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: 'icns requires at least one entry' }, label)();
    }
    const unknown = entries.find(({ type }) => !isIcnsType(type));
    if (unknown !== undefined) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: `unknown icns type ${formatTag(unknown.type)}` }, label)();
    }
    yield* requireUniqueTypes(
        entries.map(({ type }) => type),
        'type',
        label,
    );
    const oversized = entries.find(({ png }) => HEADER_SIZE + png.byteLength > MAX_UINT32);
    if (oversized !== undefined) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: `icns entry '${oversized.type}' exceeds 4 GiB limit` }, label)();
    }
    const tocSize = HEADER_SIZE + entries.length * HEADER_SIZE;
    const total = HEADER_SIZE + tocSize + Math.sumPrecise(entries.map(({ png }) => HEADER_SIZE + png.byteLength));
    if (total > MAX_UINT32) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: 'icns exceeds 4 GiB limit' }, label)();
    }
    yield* Effect.forEach(entries, ({ type, png }) => verifyIcnsPng(png, OSTYPES[type], label), { concurrency: 'unbounded' });
    const iconChunks = entries.map(({ type, png }) => ({ tag: encodeTag.encode(type), payload: png }));
    const tocPayload = TocEntries.encode(iconChunks.map(({ tag, payload }) => ({ tag, payloadSize: payload.byteLength })));
    return new Uint8Array(IcnsFile.encode([{ tag: TOC_TAG, payload: tocPayload }, ...iconChunks]));
});

const decode = Effect.fn('Icns.decode')(function* (bytes: Uint8Array, subject?: string) {
    const label = labelOf(subject);
    const rawChunks = yield* Effect.try({
        try: () => IcnsFile.decode(bytes),
        catch: IconographyError.of({ _tag: 'Unreadable', detail: 'invalid icns container' }, label),
    });
    const [first, ...rest] = rawChunks;
    const hasLeadingToc = first !== undefined && Option.contains(decodePrintableTag(first.tag), 'TOC ');
    const invalidToc = IconographyError.of({ _tag: 'Unreadable', detail: 'invalid icns toc chunk' }, label);
    const toc = hasLeadingToc ? yield* Effect.try({ try: () => TocEntries.decode(first.payload), catch: invalidToc }).pipe(Effect.filterOrFail(Array.isArrayNonEmpty, invalidToc)) : undefined;
    const tagged = (hasLeadingToc ? rest : rawChunks).map((chunk) => ({ ...chunk, printable: Option.getOrUndefined(decodePrintableTag(chunk.tag)) }));
    if (tagged.some(({ printable }) => printable === 'TOC ')) {
        return yield* invalidToc();
    }
    const [versions, icons] = Array.partition(tagged, (chunk) => (chunk.printable === 'icnV' ? Result.succeed(chunk) : Result.fail(chunk)));
    if (versions.length > 1 || versions.some(({ payload }) => payload.byteLength !== 4)) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'invalid icns version chunk' }, label)();
    }
    const chunks = yield* Effect.forEach(icons, ({ tag, printable, payload }) =>
        printable !== undefined && isIcnsType(printable) ? Effect.succeed({ type: printable, size: OSTYPES[printable], png: new Uint8Array(payload) }) : IconographyError.of({ _tag: 'Unsupported', detail: `unsupported icns chunk ${formatTag(tag)}` }, label)(),
    );
    yield* requireUniqueTypes(
        chunks.map(({ type }) => type),
        'chunk',
        label,
    );
    if (toc !== undefined && (toc.length !== chunks.length || Array.zip(toc, chunks).some(([entry, chunk]) => !Option.contains(decodePrintableTag(entry.tag), chunk.type) || entry.payloadSize !== chunk.png.byteLength))) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'icns toc mismatch' }, label)();
    }
    if (!Array.isReadonlyArrayNonEmpty(chunks)) {
        return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'icns contains no icon chunks' }, label)();
    }
    return yield* Effect.forEach(chunks, (chunk) => verifyIcnsPng(chunk.png, chunk.size, label).pipe(Effect.as(chunk)), { concurrency: 'unbounded' });
});

const render = Effect.fn('Icns.render')(function* (
    source: Master | Icon,
    options?: {
        readonly types?: readonly IcnsType[];
        readonly theme?: Theme;
        readonly frame?: (size: number) => Frame;
        readonly dpi?: number;
        readonly subject?: string;
    },
) {
    const renderer = yield* Renderer;
    const master = Icon.resolve(source);
    const subject = labelOf(
        options?.subject,
        Option.orElse(master.sourcePath, () => master.baseDir),
    );
    const requested = options?.types ?? DEFAULT_TYPES;
    if (requested.length === 0) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: 'icns requires at least one type' }, subject)();
    }
    const invalidType = requested.find(Predicate.not(isIcnsType));
    if (invalidType !== undefined) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: `unknown icns type ${formatTag(invalidType)}` }, subject)();
    }
    const types = Array.dedupe(requested);
    const customFrame = options?.frame;
    const renderOptions = {
        ...(options?.theme === undefined ? {} : { theme: options.theme }),
        ...(options?.dpi === undefined ? {} : { dpi: options.dpi }),
    };
    const renderSize = Effect.fnUntraced(function* (size: number) {
        const frame =
            customFrame === undefined
                ? Frame.square(Icon.resolve(source, size), size)
                : yield* Effect.try({
                      try: () => customFrame(size),
                      catch: IconographyError.of({ _tag: 'Unsupported', detail: `invalid icns frame for ${size}px` }, subject),
                  });
        const target = Frame.viewport(frame, Icon.resolve(source, Option.getOrUndefined(Frame.targetWidth(frame))).size).size;
        const matches = options?.dpi !== undefined && Frame.isAnyOf(['Intrinsic', 'PixelGrid'])(frame) ? frame._tag === 'Intrinsic' || frame.width === size : Math.round(target.width) === size && Math.round(target.height) === size;
        if (customFrame !== undefined && !matches) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: `icns frame does not produce ${size}x${size}` }, subject)();
        }
        return yield* renderer.png(source, { ...renderOptions, frame });
    });
    const bySize = yield* Cache.make({ capacity: types.length, lookup: renderSize });
    const pngs = yield* Effect.forEach(types, (type) => Cache.get(bySize, OSTYPES[type]), { concurrency: 'unbounded' });
    return yield* encode(
        Array.zipWith(types, pngs, (type, png) => ({ type, png })),
        subject,
    );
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
