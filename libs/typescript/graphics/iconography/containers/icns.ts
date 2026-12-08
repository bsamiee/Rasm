import { addCodecSizePrefix, assertNumberIsBetweenForCodec, combineCodec, createDecoderThatConsumesEntireByteArray, Endian, fixCodecSize, getArrayCodec, getBytesCodec, getConstantCodec, getHiddenPrefixCodec, getStructCodec, getU32Codec, getUtf8Codec, transformCodec } from '@solana/codecs';
import { Array, Effect, Option, Result, Schema, Struct } from 'effect';
import { readPng } from '#/containers/png';
import { IconographyError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const sizes = { icp4: 16, icp5: 32, icp6: 64, ic07: 128, ic08: 256, ic09: 512, ic10: 1024, ic11: 32, ic12: 64, ic13: 256, ic14: 512 } as const;

// --- [MODELS] --------------------------------------------------------------------------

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

const IconType = Schema.Literals(Struct.keys(sizes));
const decodeType = Schema.decodeUnknownOption(IconType);

class Icns extends Schema.Class<Icns, { readonly brand: unique symbol }>('Icns')({
    entries: Schema.NonEmptyArray(Schema.Struct({ type: IconType, png: Schema.Uint8Array })),
}) {
    // --- [CONSTRUCTORS]

    static readonly sizes = sizes;

    static readonly decode = Effect.fn('Icns.decode')(function* (bytes: Uint8Array, subject: string = 'icns') {
        const chunks = yield* Effect.try({ try: () => IcnsFile.decode(bytes), catch: IconographyError.of({ _tag: 'Malformed', format: 'icns' }, subject) });
        const toc = Option.filter(Array.head(chunks), ({ tag }) => tag === 'TOC ');
        const listed = yield* Effect.try({ try: () => Option.map(toc, ({ payload }) => TocEntries.decode(payload)), catch: IconographyError.of({ _tag: 'Malformed', format: 'icns' }, subject) });
        const [versions, icons] = Array.partition(Array.drop(chunks, Option.isSome(toc) ? 1 : 0), (chunk) => (chunk.tag === 'icnV' ? Result.succeed(chunk) : Result.fail(chunk)));
        const entries = yield* Effect.forEach(icons, ({ tag, payload }) => Option.match(decodeType(tag), { onNone: IconographyError.of({ _tag: 'Unsupported', format: 'icns', variant: tag }, subject), onSome: (type) => Effect.succeed({ type, png: payload.slice() }) }));
        const icns = yield* Array.match(entries, { onEmpty: IconographyError.of({ _tag: 'Malformed', format: 'icns' }, subject), onNonEmpty: (decoded) => Effect.succeed(Icns.make({ entries: decoded })) });
        yield* Effect.when(
            IconographyError.of({ _tag: 'Malformed', format: 'icns' }, subject)(),
            Effect.succeed(
                versions.length > 1 ||
                    versions.some(({ payload }) => payload.byteLength !== 4) ||
                    chunks.some(({ tag }, index) => tag === 'TOC ' && index > 0) ||
                    Option.exists(listed, (rows) => rows.length !== icns.entries.length || !Array.zip(rows, icns.entries).every(([row, entry]) => row.tag === entry.type && row.payloadSize === entry.png.byteLength)),
            ),
        );
        return yield* verified(icns, subject);
    });

    // --- [OPERATIONS]

    encode(subject: string = 'icns') {
        return verified(this, subject).pipe(
            Effect.flatMap(({ entries }) =>
                Effect.try({
                    try: () => new Uint8Array(IcnsFile.encode([{ tag: 'TOC ', payload: TocEntries.encode(entries.map(({ type, png }) => ({ tag: type, payloadSize: png.byteLength }))) }, ...entries.map(({ type, png }) => ({ tag: type, payload: png }))])),
                    catch: IconographyError.range('icns', subject),
                }),
            ),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const verified = (icns: Icns, subject: string) =>
    Array.findFirst(icns.entries, ({ type }, index) => icns.entries.findIndex((other) => other.type === type) !== index).pipe(
        Option.map(({ type }) => IconographyError.of({ _tag: 'Conflict', key: type }, subject)()),
        Effect.transposeOption,
        Effect.andThen(
            Effect.forEach(
                icns.entries,
                ({ type, png }) =>
                    readPng(png, subject).pipe(
                        Effect.filterOrFail(
                            ({ width, height }) => width === sizes[type] && height === sizes[type],
                            ({ width, height }) => IconographyError.of({ _tag: 'Bounds', ...(width === sizes[type] ? { quantity: 'height', received: height } : { quantity: 'width', received: width }), minimum: sizes[type], maximum: sizes[type] }, `${subject} ${type}`)(),
                        ),
                    ),
                { concurrency: 'unbounded', discard: true },
            ),
        ),
        Effect.as(icns),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Icns };
