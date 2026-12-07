import { addCodecSizePrefix, combineCodec, createDecoderThatConsumesEntireByteArray, Endian, fixCodecSize, getArrayCodec, getBytesCodec, getConstantCodec, getHiddenPrefixCodec, getStructCodec, getU32Codec, getUtf8Encoder, type ReadonlyUint8Array, transformCodec } from '@solana/codecs';
import { Array, Boolean, Effect, Formatter, Match, Number, Option, Predicate, Record, Result, Schema, String, Struct, pipe } from 'effect';
import { Png } from '#/containers/png';
import { IconographyError } from '#/error';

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
const HEADER_SIZE = 8;
const MAX_UINT32 = 0xff_ff_ff_ff;

// --- [MODELS] --------------------------------------------------------------------------

type IcnsType = keyof typeof OSTYPES;

const TypeSchema = Schema.Literals(Struct.keys(OSTYPES));
const isIcnsType = Schema.is(TypeSchema);
const FOURCC = fixCodecSize(getBytesCodec(), 4);
const encodeTag = getUtf8Encoder();
const TOC_TAG = encodeTag.encode('TOC ');
const ChunkLength = transformCodec(
    getU32Codec({ endian: Endian.Big }),
    (payloadSize: number) => payloadSize + HEADER_SIZE,
    (chunkLength: number) =>
        Boolean.match(chunkLength < HEADER_SIZE, {
            onTrue: () => {
                throw new RangeError('chunk length smaller than header');
            },
            onFalse: () => chunkLength - HEADER_SIZE,
        }),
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

const decodePrintableTag = (bytes: ReadonlyUint8Array): Option.Option<string> => (bytes.length === 4 && bytes.every((byte) => Number.between(byte, { minimum: 0x20, maximum: 0x7e })) ? Option.some(globalThis.String.fromCodePoint(...bytes)) : Option.none());

const formatTag = (value: unknown): string =>
    Match.value(value).pipe(
        Match.when(Predicate.isString, (text) => {
            const bytes = encodeTag.encode(text);
            return Option.match(decodePrintableTag(bytes), { onSome: (printable) => `'${printable}'`, onNone: () => `0x${bytes.toHex()}` });
        }),
        Match.when(Predicate.isUint8Array, (bytes) => Option.match(decodePrintableTag(bytes), { onSome: (printable) => `'${printable}'`, onNone: () => `0x${bytes.toHex()}` })),
        Match.orElse(Formatter.format),
    );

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
    yield* Effect.filterOrFail(Effect.succeed(entries), (list) => list.length > 0, IconographyError.of({ _tag: 'Unsupported', detail: 'icns requires at least one entry' }, label));
    yield* Option.match(
        Array.findFirst(entries, ({ type }) => !isIcnsType(type)),
        {
            onNone: () => Effect.void,
            onSome: (unknown) => IconographyError.of({ _tag: 'Unsupported', detail: `unknown icns type ${formatTag(unknown.type)}` }, label)(),
        },
    );
    yield* requireUniqueTypes(
        entries.map(({ type }) => type),
        'type',
        label,
    );
    yield* Option.match(
        Array.findFirst(entries, ({ png }) => HEADER_SIZE + png.byteLength > MAX_UINT32),
        {
            onNone: () => Effect.void,
            onSome: (oversized) => IconographyError.of({ _tag: 'Unsupported', detail: `icns entry '${oversized.type}' exceeds 4 GiB limit` }, label)(),
        },
    );
    const tocSize = HEADER_SIZE + entries.length * HEADER_SIZE;
    const total = HEADER_SIZE + tocSize + Math.sumPrecise(entries.map(({ png }) => HEADER_SIZE + png.byteLength));
    yield* Effect.filterOrFail(Effect.succeed(total), (size) => size <= MAX_UINT32, IconographyError.of({ _tag: 'Unsupported', detail: 'icns exceeds 4 GiB limit' }, label));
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
    yield* Effect.filterOrFail(Effect.succeed(tagged), (items) => !items.some(({ printable }) => printable === 'TOC '), invalidToc);
    const [versions, icons] = Array.partition(tagged, (chunk) => (chunk.printable === 'icnV' ? Result.succeed(chunk) : Result.fail(chunk)));
    yield* Effect.filterOrFail(Effect.succeed(versions), (list) => list.length <= 1 && !list.some(({ payload }) => payload.byteLength !== 4), IconographyError.of({ _tag: 'Unreadable', detail: 'invalid icns version chunk' }, label));
    const chunks = yield* Effect.forEach(icons, ({ tag, printable, payload }) =>
        printable !== undefined && isIcnsType(printable) ? Effect.succeed({ type: printable, size: OSTYPES[printable], png: new Uint8Array(payload) }) : IconographyError.of({ _tag: 'Unsupported', detail: `unsupported icns chunk ${formatTag(tag)}` }, label)(),
    );
    yield* requireUniqueTypes(
        chunks.map(({ type }) => type),
        'chunk',
        label,
    );
    const tocValid = toc === undefined || (toc.length === chunks.length && Array.zip(toc, chunks).every(([entry, chunk]) => Option.contains(decodePrintableTag(entry.tag), chunk.type) && entry.payloadSize === chunk.png.byteLength));
    yield* Effect.filterOrFail(Effect.succeed(tocValid), Boolean.Boolean, IconographyError.of({ _tag: 'Unreadable', detail: 'icns toc mismatch' }, label));
    const nonEmptyChunks = yield* Effect.filterOrFail(Effect.succeed(chunks), Array.isReadonlyArrayNonEmpty, IconographyError.of({ _tag: 'Unreadable', detail: 'icns contains no icon chunks' }, label));
    return yield* Effect.forEach(nonEmptyChunks, (chunk) => verifyIcnsPng(chunk.png, chunk.size, label).pipe(Effect.as(chunk)), { concurrency: 'unbounded' });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Icns = {
    Type: TypeSchema,
    types: OSTYPES,
    formatTag,
    encode,
    decode,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Icns };
