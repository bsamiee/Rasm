import {
    addCodecSizePrefix,
    assertNumberIsBetweenForCodec,
    bytesEqual,
    combineCodec,
    createDecoderThatConsumesEntireByteArray,
    Endian,
    fixCodecSize,
    getArrayCodec,
    getArrayEncoder,
    getBytesCodec,
    getConstantCodec,
    getF32Codec,
    getHiddenPrefixCodec,
    getStructCodec,
    getStructEncoder,
    getU32Codec,
    transformCodec,
} from '@solana/codecs';
import { Array, Effect, Option, Result, Schema, Struct } from 'effect';
import { hasPngSignature } from 'fast-png';
import { readPng } from '#/containers/read-png';
import { IconographyError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const types = {
    icp4: { points: 16, scale: 1 },
    ic04: { points: 16, scale: 1 },
    icsb: { points: 18, scale: 1 },
    sb24: { points: 24, scale: 1 },
    icp5: { points: 32, scale: 1 },
    ic05: { points: 32, scale: 1 },
    icp6: { points: 48, scale: 1 },
    ic07: { points: 128, scale: 1 },
    ic08: { points: 256, scale: 1 },
    ic09: { points: 512, scale: 1 },
    ic11: { points: 16, scale: 2 },
    icsB: { points: 18, scale: 2 },
    SB24: { points: 24, scale: 2 },
    ic12: { points: 32, scale: 2 },
    ic13: { points: 128, scale: 2 },
    ic14: { points: 256, scale: 2 },
    ic10: { points: 512, scale: 2 },
} as const satisfies Record<string, { readonly points: number; readonly scale: 1 | 2 }>;

// --- [MODELS] --------------------------------------------------------------------------

const Tag = transformCodec(
    fixCodecSize(getBytesCodec(), 4),
    (tag: string) => Uint8Array.from(tag, (char) => char.charCodeAt(0)),
    (bytes) => String.fromCharCode(...bytes),
);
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
const TocEntries = getArrayEncoder(
    getStructEncoder([
        ['tag', Tag],
        ['payloadSize', ChunkLength],
    ]),
    { size: 'remainder' },
);
const RawVersion = getF32Codec({ endian: Endian.Big });
const Version = combineCodec(RawVersion, createDecoderThatConsumesEntireByteArray(RawVersion));

const Toc = Schema.Literal('TOC ');
const VersionTag = Schema.Literal('icnV');
const isReserved = Schema.is(Schema.Union([Toc, VersionTag]));
const Type = Schema.Literals(Struct.keys(types));
const decodeType = Schema.decodeUnknownOption(Type);
const Entry = Schema.TaggedUnion({
    Image: { type: Type, png: Schema.Uint8Array },
    Opaque: {
        tag: Schema.String.check(
            Schema.isPattern(/^[^Ā-\u{10FFFF}]{4}$/u),
            Schema.makeFilter((tag: string) => !isReserved(tag)),
        ),
        bytes: Schema.Uint8Array,
    },
});
const chunkOf = Entry.match({ Image: ({ type, png }) => ({ tag: type, payload: png }), Opaque: ({ tag, bytes }) => ({ tag, payload: bytes }) });
const rowOf = ({ tag, payload }: Parameters<typeof IcnsFile.encode>[0][number]) => ({ tag, payloadSize: payload.byteLength });

class Icns extends Schema.Class<Icns, { readonly brand: unique symbol }>('Icns')({
    entries: Schema.NonEmptyArray(Entry),
    toc: Schema.Boolean.pipe(Schema.withConstructorDefault(Effect.succeed(true))),
    version: Schema.optionalKey(Schema.Finite),
}) {
    // --- [FORMAT]

    static readonly types = types;
    static readonly Entry = Entry;
    static readonly pixels = (type: keyof typeof types) => types[type].points * types[type].scale;

    // --- [CONSTRUCTORS]

    static readonly decode = Effect.fn('Icns.decode')(function* (bytes: Uint8Array, subject: string = 'icns') {
        const malformed = IconographyError.from({ _tag: 'Malformed', format: 'icns' }, subject);
        const chunks = yield* Effect.try({ try: () => IcnsFile.decode(bytes), catch: malformed });
        const toc = Array.head(chunks).pipe(Option.filter(({ tag }) => Schema.is(Toc)(tag)));
        const [versions, listed] = Array.partition(Array.drop(chunks, Option.isSome(toc) ? 1 : 0), (chunk) => (Schema.is(VersionTag)(chunk.tag) ? Result.succeed(chunk.payload) : Result.fail(chunk)));
        if (versions.length > 1) {
            return yield* IconographyError.of({ _tag: 'Conflict', key: VersionTag.literal }, subject);
        }
        yield* Effect.when(
            malformed(),
            toc.pipe(
                Option.exists(({ payload }) => !bytesEqual(payload, TocEntries.encode(listed.map(rowOf)))),
                Effect.succeed,
            ),
        );
        const version = yield* Effect.try({ try: () => Array.head(versions).pipe(Option.map((payload) => Version.decode(payload))), catch: malformed });
        const icns = yield* Schema.decodeUnknownEffect(Icns)({
            entries: listed.map(({ tag, payload }) =>
                decodeType(tag).pipe(
                    Option.filter(() => hasPngSignature(payload)),
                    Option.match({
                        onNone: () => ({ _tag: 'Opaque', tag, bytes: payload.slice() }),
                        onSome: (type) => ({ _tag: 'Image', type, png: payload.slice() }),
                    }),
                ),
            ),
            toc: Option.isSome(toc),
            ...version.pipe(
                Option.map((value) => ({ version: value })),
                Option.getOrUndefined,
            ),
        }).pipe(Effect.mapError(malformed));
        return yield* verified(icns, subject);
    });

    // --- [OPERATIONS]

    encode(subject: string = 'icns') {
        return verified(this, subject).pipe(
            Effect.flatMap(({ entries, toc, version }) =>
                Effect.try({
                    try: () => {
                        const chunks = entries.map(chunkOf);
                        return new Uint8Array(IcnsFile.encode([...(toc ? [{ tag: Toc.literal, payload: TocEntries.encode(chunks.map(rowOf)) }] : []), ...chunks, ...(version === undefined ? [] : [{ tag: VersionTag.literal, payload: Version.encode(version) }])]));
                    },
                    catch: IconographyError.range('icns', subject),
                }),
            ),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const verified = (icns: Icns, subject: string) => {
    const tags = icns.entries.map((entry) => chunkOf(entry).tag);
    return Array.findFirst(tags, (tag, index) => tags.indexOf(tag) !== index).pipe(
        Option.map((tag) => IconographyError.of({ _tag: 'Conflict', key: tag }, subject)),
        Effect.transposeOption,
        Effect.andThen(
            Effect.forEach(
                Array.filter(icns.entries, Entry.guards.Image),
                ({ type, png }) => {
                    const pixels = Icns.pixels(type);
                    return readPng(png, subject).pipe(
                        Effect.filterOrFail(
                            ({ width, height }) => width === pixels && height === pixels,
                            ({ width, height }) => IconographyError.of({ _tag: 'Bounds', ...(width === pixels ? { quantity: 'height', received: height } : { quantity: 'width', received: width }), minimum: pixels, maximum: pixels }, `${subject} ${type}`),
                        ),
                    );
                },
                { concurrency: 'unbounded', discard: true },
            ),
        ),
        Effect.as(icns),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Icns };
