import { Context, DateTime, Effect, Function, Match, Option, Schema, SchemaGetter, SchemaTransformation, Semaphore, String, Struct, UndefinedOr } from 'effect';
import { HttpClient } from 'effect/http';
import { MediaError } from '#/errors';
import { Metadata } from '#/metadata';

// --- [VALUES] --------------------------------------------------------------------------

const permit = Semaphore.makeUnsafe(1);
const WASM = { folder: 'exiftool', file: 'zeroperl.wasm' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const tag = Schema.optionalKey(Schema.String).pipe(Schema.decodeTo(Schema.optionalKey(Schema.NonEmptyString), SchemaTransformation.transformOptional({ decode: Option.filter(String.isNonEmpty), encode: Function.identity })));
const stamp = Schema.optionalKey(Schema.String).pipe(
    Schema.decodeTo(
        Schema.optionalKey(Schema.String),
        SchemaTransformation.transformOptional({ decode: Option.flatMap((value) => Option.map(DateTime.makeZonedFromString(value.replace(/^(?<year>\d{4}):(?<month>\d{2}):(?<day>\d{2}) /v, '$<year>-$<month>-$<day>T').replace(/Z$/v, '+00:00')), DateTime.formatIsoZoned)), encode: Function.identity }),
    ),
);
const Tags = Schema.Struct({ DateTimeOriginal: stamp, CreateDate: stamp, Creator: tag, Copyright: tag, Make: tag, Model: tag, LensModel: tag, ProfileDescription: tag });
const readArgs = ['-json', '-n', '-q', '-q', '-use', 'MWG', '-sep', ', ', '-api', 'StructFormat=JSONQ', '-api', 'QuickTimeUTC', ...Struct.keys(Tags.fields).map((name) => `-${name}`)];
const Output = Schema.fromJsonString(
    Schema.Tuple([
        Tags.pipe(
            Schema.decodeTo(Metadata, {
                decode: SchemaGetter.transform(({ DateTimeOriginal, CreateDate, Make, Model, LensModel, ...named }) => ({
                    ...Struct.renameKeys(named, { Creator: 'creator', Copyright: 'copyright', ProfileDescription: 'profile' }),
                    ...UndefinedOr.map(DateTimeOriginal ?? CreateDate, (captured) => ({ captured })),
                    ...(Make !== undefined && Model !== undefined && { camera: { make: Make, model: Model, ...UndefinedOr.map(LensModel, (lens) => ({ lens })) } }),
                })),
                encode: SchemaGetter.forbiddenEncoding,
            }),
        ),
    ]),
);

class MetadataEngine extends Context.Service<MetadataEngine>()('@rasm/web-media/ingest/file-metadata/MetadataEngine', {
    make: (base: URL) =>
        Effect.map(HttpClient.HttpClient, (client) => {
            const wasm = HttpClient.filterStatusOk(client)
                .get(new URL(`${WASM.folder}/${WASM.file}`, base))
                .pipe(
                    Effect.flatMap((response) => response.arrayBuffer),
                    Effect.map((bytes) => new Response(bytes)),
                );
            const run = Effect.fnUntraced(function* <A>(file: File, call: (loaded: Awaited<ReturnType<typeof exiftool>>, fetch: () => Promise<Response>) => Promise<A>) {
                const unavailable = MediaError.from({ _tag: 'Unavailable' }, file.name);
                const loaded = yield* Effect.tryPromise({ try: exiftool, catch: unavailable });
                const context = yield* Effect.context<never>();
                return yield* Effect.tryPromise({ try: () => call(loaded, () => Effect.runPromiseWith(context)(wasm)), catch: unavailable }).pipe(Effect.uninterruptible);
            }, permit.withPermit);
            return {
                read: Effect.fn('MetadataEngine.read')(function* (file: File) {
                    const result = yield* run(file, ({ parseMetadata }, fetch) => parseMetadata(file, { fetch, args: readArgs }));
                    const unreadable = MediaError.from({ _tag: 'Unreadable' }, file.name);
                    const [metadata] = result.success ? yield* Effect.mapError(decodeOutput(result.data), unreadable) : yield* unreadable(result.error);
                    return metadata;
                }),
                strip: Effect.fn('MetadataEngine.strip')(function* (file: File) {
                    const result = yield* run(file, ({ writeMetadata }, fetch) => writeMetadata(file, { 'Location:all': '', '*Serial*': '', 'MakerNotes:all': '' }, { fetch, args: ['-m', '-q', '-q', '-if', 'Image::ExifTool::CanWrite($FileTypeExtension)'] }));
                    return yield* Match.value(result).pipe(
                        Match.when({ success: true }, ({ data }) => Effect.succeed(new File([data], file.name, { type: file.type, lastModified: file.lastModified }))),
                        Match.when({ exitCode: 2 }, ({ error }) => MediaError.of({ _tag: 'Unsupported' }, file.name, error)),
                        Match.orElse(({ error }) => MediaError.of({ _tag: 'Unreadable' }, file.name, error)),
                    );
                }),
            };
        }),
}) {
    static readonly wasm = WASM;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const exiftool = () => import('@uswriting/exiftool');
const decodeOutput = Schema.decodeEffect(Output);

// --- [EXPORTS] -------------------------------------------------------------------------

export { MetadataEngine };
