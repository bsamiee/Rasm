import { Context, DateTime, Effect, Function, Layer, Match, Option, Schema, SchemaGetter, SchemaTransformation, Semaphore, String, Struct } from 'effect';
import { HttpClient } from 'effect/http';
import { MediaError } from '#/errors';

// --- [MODELS] --------------------------------------------------------------------------

const tag = Schema.optionalKey(Schema.String).pipe(Schema.decodeTo(Schema.optionalKey(Schema.NonEmptyString), SchemaTransformation.transformOptional({ decode: Option.filter(String.isNonEmpty), encode: Function.identity })));
const stamp = Schema.optionalKey(Schema.String).pipe(
    Schema.decodeTo(
        Schema.optionalKey(Schema.String),
        SchemaTransformation.transformOptional({
            decode: Option.flatMap((value) => Option.map(DateTime.makeZonedFromString(value.replace(/^(?<year>\d{4}):(?<month>\d{2}):(?<day>\d{2}) /u, '$<year>-$<month>-$<day>T').replace(/Z$/u, '+00:00')), DateTime.formatIsoZoned)),
            encode: Function.identity,
        }),
    ),
);
const Tags = Schema.Struct({ DateTimeOriginal: stamp, CreateDate: stamp, Creator: tag, Copyright: tag, Make: tag, Model: tag, LensModel: tag, ProfileDescription: tag });
const exiftool = () => import('@uswriting/exiftool');
class Engine extends Context.Service<Engine, { readonly read: (file: File) => Effect.Effect<Metadata, MediaError>; readonly strip: (file: File) => Effect.Effect<File, MediaError> }>()('@rasm/web-media/metadata/Engine') {}

class Metadata extends Schema.Class<Metadata, { readonly brand: unique symbol }>('Metadata')({
    captured: Schema.optionalKey(Schema.DateTimeZonedFromString),
    creator: Schema.optionalKey(Schema.NonEmptyString),
    copyright: Schema.optionalKey(Schema.NonEmptyString),
    camera: Schema.optionalKey(Schema.Struct({ make: Schema.NonEmptyString, model: Schema.NonEmptyString, lens: Schema.optionalKey(Schema.NonEmptyString) })),
    profile: Schema.optionalKey(Schema.NonEmptyString),
}) {
    static readonly wasm = { folder: 'exiftool', file: 'zeroperl.wasm' } as const;
    static readonly Engine = Engine;
    static readonly #permit = Semaphore.makeUnsafe(1);
    static readonly #read = ['-json', '-n', '-q', '-q', '-use', 'MWG', '-sep', ', ', '-api', 'StructFormat=JSONQ', '-api', 'QuickTimeUTC', ...Struct.keys(Tags.fields).map((name) => `-${name}`)];
    static readonly #output = Schema.fromJsonString(
        Schema.Tuple([
            Tags.pipe(
                Schema.decodeTo(Metadata, {
                    decode: SchemaGetter.transform(({ DateTimeOriginal, CreateDate, Make, Model, LensModel, ...named }) => ({
                        ...Struct.renameKeys(named, { Creator: 'creator', Copyright: 'copyright', ProfileDescription: 'profile' }),
                        ...Option.fromUndefinedOr(DateTimeOriginal ?? CreateDate).pipe(
                            Option.map((captured) => ({ captured })),
                            Option.getOrUndefined,
                        ),
                        ...Option.all({ make: Option.fromUndefinedOr(Make), model: Option.fromUndefinedOr(Model) }).pipe(
                            Option.map((camera) => ({
                                camera: {
                                    ...camera,
                                    ...Option.fromUndefinedOr(LensModel).pipe(
                                        Option.map((lens) => ({ lens })),
                                        Option.getOrUndefined,
                                    ),
                                },
                            })),
                            Option.getOrUndefined,
                        ),
                    })),
                    encode: SchemaGetter.forbidden(() => 'ExifTool tags decode into Metadata alone'),
                }),
            ),
        ]),
    );
    static readonly layer = (base: URL) =>
        Layer.effect(
            Metadata.Engine,
            HttpClient.HttpClient.pipe(
                Effect.map((client) => {
                    const wasm = HttpClient.filterStatusOk(client)
                        .get(new URL(`${Metadata.wasm.folder}/${Metadata.wasm.file}`, base))
                        .pipe(
                            Effect.flatMap((response) => response.arrayBuffer),
                            Effect.map((bytes) => new Response(bytes)),
                        );
                    const run = Effect.fnUntraced(function* <A>(file: File, call: (loaded: Awaited<ReturnType<typeof exiftool>>, fetch: () => Promise<Response>) => Promise<A>) {
                        const unavailable = MediaError.of({ _tag: 'Unavailable' }, file.name);
                        const loaded = yield* Effect.tryPromise({ try: exiftool, catch: unavailable });
                        const context = yield* Effect.context<never>();
                        return yield* Effect.tryPromise({ try: () => call(loaded, () => Effect.runPromiseWith(context)(wasm)), catch: unavailable }).pipe(Effect.uninterruptible);
                    }, Metadata.#permit.withPermit);
                    return Metadata.Engine.of({
                        read: Effect.fn('Metadata.read')(function* (file: File) {
                            const result = yield* run(file, ({ parseMetadata }, fetch) => parseMetadata(file, { fetch, args: Metadata.#read }));
                            const unreadable = MediaError.of({ _tag: 'Unreadable' }, file.name);
                            const [metadata] = result.success ? yield* Effect.mapError(Schema.decodeEffect(Metadata.#output)(result.data), unreadable) : yield* unreadable(result.error);
                            return metadata;
                        }),
                        strip: Effect.fn('Metadata.strip')(function* (file: File) {
                            const result = yield* run(file, ({ writeMetadata }, fetch) => writeMetadata(file, { 'Location:all': '', '*Serial*': '', 'MakerNotes:all': '' }, { fetch, args: ['-m', '-q', '-q', '-if', 'Image::ExifTool::CanWrite($FileTypeExtension)'] }));
                            return yield* Match.value(result).pipe(
                                Match.when({ success: true }, ({ data }) => Effect.succeed(new File([data], file.name, { type: file.type, lastModified: file.lastModified }))),
                                Match.when({ exitCode: 2 }, ({ error }) => MediaError.of({ _tag: 'Unsupported' }, file.name)(error)),
                                Match.orElse(({ error }) => MediaError.of({ _tag: 'Unreadable' }, file.name)(error)),
                            );
                        }),
                    });
                }),
            ),
        );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Metadata };
