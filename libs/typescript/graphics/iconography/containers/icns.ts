import {
    addCodecSizePrefix,
    combineCodec,
    createDecoderThatConsumesEntireByteArray,
    Endian,
    fixCodecSize,
    getArrayCodec,
    getArrayDecoder,
    getBytesCodec,
    getConstantCodec,
    getHiddenPrefixCodec,
    getStructCodec,
    getStructDecoder,
    getU32Codec,
    getUtf8Encoder,
    type ReadonlyUint8Array,
    transformCodec,
    transformDecoder,
} from '@solana/codecs';
import { Array, Effect, Formatter, Option, Predicate, Schema, String, Struct } from 'effect';
import { Png } from '#/containers/png';
import { IconographyError } from '#/error';
import { Frame } from '#/frame';
import { Icon } from '#/icon';
import type { Master } from '#/master';
import type { Palette } from '#/palette';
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
const HEADER_SIZE = 8;
const MAX_UINT32 = 0xff_ff_ff_ff;

// --- [MODELS] --------------------------------------------------------------------------

const isIcnsType = Schema.is(Schema.Literals(Struct.keys(OSTYPES)));
const FOURCC = fixCodecSize(getBytesCodec(), 4);
const encodeTag = getUtf8Encoder();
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
const TocEntries = createDecoderThatConsumesEntireByteArray(
    transformDecoder(
        getArrayDecoder(
            getStructDecoder([
                ['tag', FOURCC],
                ['payloadSize', ChunkLength],
            ]),
            { size: 'remainder' },
        ),
        (entries) => {
            if (entries.length === 0) {
                throw new RangeError('empty icns toc chunk');
            }
            return entries;
        },
    ),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const labelOf = (subject?: string, fallback: Option.Option<string> = Option.none()) => Option.getOrElse(Option.firstSomeOf([Option.filter(Option.fromUndefinedOr(subject?.trim()), String.isNonEmpty), fallback]), () => 'icns');

const decodePrintableTag = (bytes: ReadonlyUint8Array): Option.Option<string> => (bytes.length === 4 && bytes.every((byte) => byte >= 0x20 && byte <= 0x7e) ? Option.some(globalThis.String.fromCodePoint(...bytes)) : Option.none());

const formatTag = (value: unknown) => {
    if (typeof value !== 'string' && !Predicate.isUint8Array(value)) {
        return Formatter.format(value);
    }
    const bytes = typeof value === 'string' ? encodeTag.encode(value) : value;
    return Option.match(decodePrintableTag(bytes), { onSome: (text) => `'${text}'`, onNone: () => `0x${bytes.toHex()}` });
};

const verifyIcnsPng = (png: Uint8Array, expectedSize: number, subject: string) =>
    Png.read(png, 'icns', subject, (width, height) => (width !== expectedSize || height !== expectedSize ? IconographyError.of({ _tag: 'Unsupported', detail: `icns entry ${width}x${height} does not match ${expectedSize}x${expectedSize}` }, subject)() : Effect.void));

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
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: `duplicate icns type '${type}'` }, label)();
        }
        seen.add(type);
        const chunkLength = HEADER_SIZE + png.byteLength;
        if (chunkLength > MAX_UINT32) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: `icns entry '${type}' exceeds 4 GiB limit` }, label)();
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
    const [first, ...rest] = rawChunks;
    const hasLeadingToc = first !== undefined && Option.contains(decodePrintableTag(first.tag), 'TOC ');
    const toc = hasLeadingToc
        ? yield* Effect.try({
              try: () => TocEntries.decode(first.payload),
              catch: IconographyError.of({ _tag: 'Unreadable', detail: 'invalid icns toc chunk' }, label),
          })
        : undefined;
    const byType = new Map<keyof typeof OSTYPES, { readonly type: keyof typeof OSTYPES; readonly size: number; readonly png: Uint8Array }>();
    let sawVersion = false;
    for (const { tag, payload } of hasLeadingToc ? rest : rawChunks) {
        const printable = Option.getOrUndefined(decodePrintableTag(tag));
        if (printable === 'TOC ') {
            return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'invalid icns toc chunk' }, label)();
        }
        if (printable === 'icnV' && (sawVersion || payload.byteLength !== 4)) {
            return yield* IconographyError.of({ _tag: 'Unreadable', detail: 'invalid icns version chunk' }, label)();
        }
        if (printable === 'icnV') {
            sawVersion = true;
        } else if (printable === undefined || !isIcnsType(printable)) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: `unsupported icns chunk ${formatTag(tag)}` }, label)();
        } else if (byType.has(printable)) {
            return yield* IconographyError.of({ _tag: 'Unsupported', detail: `duplicate icns chunk '${printable}'` }, label)();
        } else {
            byType.set(printable, { type: printable, size: OSTYPES[printable], png: new Uint8Array(payload.buffer, payload.byteOffset, payload.byteLength) });
        }
    }
    const chunks = byType.values().toArray();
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
    const invalidType = requested.find(Predicate.not(isIcnsType));
    if (invalidType !== undefined) {
        return yield* IconographyError.of({ _tag: 'Unsupported', detail: `unknown icns type ${formatTag(invalidType)}` }, subject)();
    }
    const types = Array.dedupe(requested);
    const uniqueSizes = Array.dedupe(types.map((type) => OSTYPES[type]));
    const customFrame = options?.frame;
    const frames =
        customFrame === undefined
            ? uniqueSizes.map((size) => Frame.square(Icon.resolve(source, size), size))
            : yield* Effect.forEach(
                  uniqueSizes,
                  Effect.fnUntraced(function* (size) {
                      const frame = yield* Effect.try({
                          try: () => customFrame(size),
                          catch: IconographyError.of({ _tag: 'Unsupported', detail: `invalid icns frame for ${size}px` }, subject),
                      });
                      const target = Frame.viewport(frame, Icon.resolve(source, Option.getOrUndefined(Frame.targetWidth(frame))).size).size;
                      const matches = options?.dpi !== undefined && Frame.isAnyOf(['Intrinsic', 'PixelGrid'])(frame) ? Frame.guards.Intrinsic(frame) || frame.width === size : Math.round(target.width) === size && Math.round(target.height) === size;
                      return matches ? frame : yield* IconographyError.of({ _tag: 'Unsupported', detail: `icns frame does not produce ${size}x${size}` }, subject)();
                  }),
              );
    const renderOptions = {
        ...(options?.palette === undefined ? {} : { palette: options.palette }),
        ...(options?.dpi === undefined ? {} : { dpi: options.dpi }),
    };
    const pngs = yield* Effect.forEach(frames, (frame) => renderer.png(source, { ...renderOptions, frame }), { concurrency: 'unbounded' });
    const bySize = new Map(Array.zip(uniqueSizes, pngs));
    const entries = yield* Effect.forEach(
        types,
        Effect.fnUntraced(function* (type) {
            const png = yield* Effect.fromNullishOr(bySize.get(OSTYPES[type])).pipe(Effect.orDie);
            return { type, png };
        }),
    );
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
