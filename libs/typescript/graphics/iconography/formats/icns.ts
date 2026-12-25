import { addCodecSizePrefix, combineCodec, createDecoderThatConsumesEntireByteArray, Endian, fixCodecSize, getArrayCodec, getArrayEncoder, getBytesCodec, getConstantCodec, getHiddenPrefixCodec, getStructCodec, getStructEncoder, getU32Codec, transformCodec } from '@solana/codecs';
import { Array, Effect, Function, Record, Result, Schema, Struct } from 'effect';
import { hasPngSignature } from 'fast-png';
import { IconographyError } from '#/errors';
import type { IconFamily } from '#/family';
import { Png } from '#/formats/png';
import { Frame } from '#/rendering/frame';
import { Renderer } from '#/rendering/renderer';

// --- [VALUES] --------------------------------------------------------------------------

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
const CONTENTS = 'TOC ';

const pixelWidth = (type: keyof typeof types): number => types[type].points * types[type].scale;

// --- [TYPES] ---------------------------------------------------------------------------

const Tag = transformCodec(
    fixCodecSize(getBytesCodec(), 4),
    (type: string) => Uint8Array.from(type, (character) => character.charCodeAt(0)),
    (bytes) => String.fromCharCode(...bytes),
);
const Dword = getU32Codec({ endian: Endian.Big });
const HEADER = Tag.fixedSize + Dword.fixedSize;
const ChunkLength = transformCodec(
    Dword,
    (payload: number) => payload + HEADER,
    (length: number) => length - HEADER,
);
const Chunks = getHiddenPrefixCodec(
    addCodecSizePrefix(
        getArrayCodec(
            getStructCodec([
                ['type', Tag],
                ['bytes', addCodecSizePrefix(getBytesCodec(), ChunkLength)],
            ]),
            { size: 'remainder' },
        ),
        ChunkLength,
    ),
    [getConstantCodec(Tag.encode('icns'))],
);
const File = combineCodec(Chunks, createDecoderThatConsumesEntireByteArray(Chunks));
const Contents = getArrayEncoder(
    getStructEncoder([
        ['type', Tag],
        ['size', ChunkLength],
    ]),
    { size: 'remainder' },
);

const Chunk = Schema.Struct({ type: Schema.String.check(Schema.isPattern(/^[^Ā-\u{10FFFF}]{4}$/v)), bytes: Schema.Uint8Array });

class Icns extends Schema.Class<Icns, { readonly brand: unique symbol }>('Icns')({
    chunks: Schema.Array(Chunk).check(
        Schema.isMinLength(1),
        Schema.makeFilter((chunks) => Array.dedupe(chunks.map(Struct.get('type'))).length === chunks.length, { expected: 'one chunk per type' }),
        Schema.makeFilter((chunks) => imagesOf(chunks).every(([type, bytes]) => Result.match(Png.decode(bytes, type), { onFailure: Function.constFalse, onSuccess: ({ width, height }) => width === pixelWidth(type) && height === width })), { expected: 'each image at the pixels of its type' }),
    ),
}) {
    static readonly types = types;
    static readonly pixelWidth = pixelWidth;

    static readonly of = (images: Partial<Readonly<Record<keyof typeof types, Uint8Array>>>, subject: string = 'icns'): Result.Result<Icns, IconographyError> =>
        Result.gen(function* () {
            const chunks = Struct.keys(images).flatMap((type) => Array.fromNullishOr(images[type]).map((bytes) => ({ type, bytes })));
            yield* Array.isArrayNonEmpty(chunks) ? Result.void : Result.fail(IconographyError.of({ _tag: 'Missing', names: ['image'] }, subject));
            yield* Result.all(
                chunks.map(({ type, bytes }) =>
                    Result.flatMap(Png.decode(bytes, `${subject} ${type}`), ({ width, height }) => {
                        const side = pixelWidth(type);
                        const wrongLength = [width, height].find((length) => length !== side);
                        return wrongLength === undefined ? Result.void : Result.fail(IconographyError.of({ _tag: 'Bounds', quantity: type, received: wrongLength, minimum: side, maximum: side }, subject));
                    }),
                ),
            );
            return Icns.make({ chunks }, { disableChecks: true });
        });

    static readonly render = Effect.fn('Icns.render')(function* (
        icon: IconFamily,
        { types: requested = Struct.keys(types), frame = (width) => Frame.cases.Square.make({ width }), ...rendition }: Omit<typeof Renderer.Rendition.Type, 'frame'> & { readonly types?: readonly (keyof typeof types)[]; readonly frame?: (size: number) => Frame } = {},
    ) {
        const { png } = yield* Renderer;
        const images = yield* Effect.forEach(Map.groupBy(requested, Icns.pixelWidth), ([size, group]) => Effect.map(png(icon, { ...rendition, frame: frame(size) }), (bytes) => group.map((type) => [type, bytes] as const)), { concurrency: 'unbounded' });
        return yield* Effect.fromResult(Icns.of(Record.fromEntries(images.flat()), icon.select().subject));
    });

    static readonly decode = (bytes: Uint8Array, subject: string = 'icns'): Result.Result<Icns, IconographyError> =>
        Result.try({
            try: () =>
                Icns.make({
                    chunks: File.decode(bytes)
                        .filter(({ type }) => type !== CONTENTS)
                        .map(({ type, bytes: payload }) => ({ type, bytes: payload.slice() })),
                }),
            catch: IconographyError.from({ _tag: 'Malformed', format: 'icns' }, subject),
        });

    images(): Partial<Record<keyof typeof types, Uint8Array>> {
        return Record.fromEntries(imagesOf(this.chunks));
    }

    encode({ contents = true }: { readonly contents?: boolean } = {}): Uint8Array {
        return new Uint8Array(File.encode([...(contents ? [{ type: CONTENTS, bytes: Contents.encode(this.chunks.map(({ type, bytes }) => ({ type, size: bytes.byteLength }))) }] : []), ...this.chunks]));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isType = Schema.is(Schema.Literals(Struct.keys(types)));

const imagesOf = (chunks: readonly (typeof Chunk.Type)[]) => Array.filterMap(chunks, ({ type, bytes }) => (isType(type) && hasPngSignature(bytes) ? Result.succeed([type, bytes] as const) : Result.failVoid));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Icns };
