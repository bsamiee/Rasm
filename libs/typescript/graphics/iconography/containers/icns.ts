import { addCodecSizePrefix, assertNumberIsBetweenForCodec, combineCodec, createDecoderThatConsumesEntireByteArray, Endian, fixCodecSize, getArrayCodec, getBytesCodec, getConstantCodec, getHiddenPrefixCodec, getStructCodec, getU32Codec, getUtf8Codec, transformCodec } from '@solana/codecs';
import { Array, Effect, Formatter, Option, Result, Schema, Struct } from 'effect';
import { readPng } from '#/containers/png';
import { IconographyError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const sizes = { icp4: 16, icp5: 32, icp6: 64, ic07: 128, ic08: 256, ic09: 512, ic10: 1024, ic11: 32, ic12: 64, ic13: 256, ic14: 512 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Type = Schema.Literals(Struct.keys(sizes));
const Tag = fixCodecSize(getUtf8Codec(), 4);
const ChunkLength = transformCodec(
    getU32Codec({ endian: Endian.Big }),
    (payload: number) => payload + 8,
    (length: number) => {
        assertNumberIsBetweenForCodec('icns chunk length', 8, 0xff_ff_ff_ff, length);
        return length - 8;
    },
);
const RawIcnsFile = getHiddenPrefixCodec(
    addCodecSizePrefix(
        getArrayCodec(
            getStructCodec([
                ['tag', Tag],
                ['payload', addCodecSizePrefix(getBytesCodec(), ChunkLength)],
            ]),
            { size: 'remainder' },
        ),
        ChunkLength,
    ),
    [getConstantCodec(Tag.encode('icns'))],
);
const IcnsFile = combineCodec(RawIcnsFile, createDecoderThatConsumesEntireByteArray(RawIcnsFile));
const RawTocEntries = getArrayCodec(
    getStructCodec([
        ['tag', Tag],
        ['payloadSize', ChunkLength],
    ]),
    { size: 'remainder' },
);
const TocEntries = combineCodec(RawTocEntries, createDecoderThatConsumesEntireByteArray(RawTocEntries));

// --- [OPERATIONS] ----------------------------------------------------------------------

const verified = <A extends { readonly type: keyof typeof sizes; readonly png: Uint8Array }>(entries: readonly A[], subject: string) =>
    Array.findFirst(entries, ({ type }, index) => entries.findIndex((other) => other.type === type) !== index).pipe(
        Option.map(({ type }) => IconographyError.of({ _tag: 'Unsupported', detail: `duplicate icns ${type}` }, subject)()),
        Effect.transposeOption,
        Effect.andThen(
            Effect.forEach(
                entries,
                (entry) =>
                    readPng(entry.png, subject).pipe(
                        Effect.filterOrFail(
                            ({ width, height }) => width === sizes[entry.type] && height === sizes[entry.type],
                            ({ width, height }) => IconographyError.of({ _tag: 'Unsupported', detail: `icns ${entry.type} entry ${width}x${height} is not ${sizes[entry.type]}px` }, subject)(),
                        ),
                        Effect.as(entry),
                    ),
                { concurrency: 'unbounded' },
            ),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Icns = {
    sizes,
    encode: Effect.fn('Icns.encode')(function* (entries: Array.NonEmptyReadonlyArray<{ readonly type: keyof typeof sizes; readonly png: Uint8Array }>, subject: string = 'icns') {
        yield* verified(entries, subject);
        return yield* Effect.try({
            try: () => new Uint8Array(IcnsFile.encode([{ tag: 'TOC ', payload: TocEntries.encode(entries.map(({ type, png }) => ({ tag: type, payloadSize: png.byteLength }))) }, ...entries.map(({ type, png }) => ({ tag: type, payload: png }))])),
            catch: IconographyError.of({ _tag: 'Unsupported', detail: 'icns exceeds its 32-bit lengths' }, subject),
        });
    }),
    decode: Effect.fn('Icns.decode')(function* (bytes: Uint8Array, subject: string = 'icns') {
        const chunks = yield* Effect.try({ try: () => IcnsFile.decode(bytes), catch: IconographyError.of({ _tag: 'Unreadable', detail: 'invalid icns container' }, subject) });
        const toc = Option.filter(Array.head(chunks), ({ tag }) => tag === 'TOC ');
        const listed = yield* Effect.try({ try: () => Option.map(toc, ({ payload }) => TocEntries.decode(payload)), catch: IconographyError.of({ _tag: 'Unreadable', detail: 'invalid icns table of contents' }, subject) });
        const [versions, icons] = Array.partition(Array.drop(chunks, Option.isSome(toc) ? 1 : 0), (chunk) => (chunk.tag === 'icnV' ? Result.succeed(chunk) : Result.fail(chunk)));
        const entries = yield* Effect.forEach(icons, ({ tag, payload }) =>
            Schema.decodeUnknownEffect(Type)(tag).pipe(Effect.mapBoth({ onFailure: IconographyError.of({ _tag: 'Unsupported', detail: `unsupported icns chunk ${Formatter.format(tag)}` }, subject), onSuccess: (type) => ({ type, png: new Uint8Array(payload) }) })),
        );
        yield* Effect.when(
            IconographyError.of({ _tag: 'Unreadable', detail: 'invalid icns table of contents' }, subject)(),
            Effect.succeed(
                Array.isReadonlyArrayEmpty(entries) ||
                    versions.length > 1 ||
                    versions.some(({ payload }) => payload.byteLength !== 4) ||
                    chunks.some(({ tag }, index) => tag === 'TOC ' && index > 0) ||
                    Option.exists(listed, (rows) => rows.length !== entries.length || !Array.zip(rows, entries).every(([row, entry]) => row.tag === entry.type && row.payloadSize === entry.png.byteLength)),
            ),
        );
        return yield* verified(entries, subject);
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Icns };
