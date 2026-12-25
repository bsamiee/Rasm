import type { ExifTags } from '@uswriting/exiftool';
import { Context, DateTime, Duration, Effect, Exit, Function, Layer, Match, Option, Schema, SchemaGetter, SchemaTransformation, Scope, Semaphore, String, Struct, UndefinedOr } from 'effect';
import { WebMediaError } from '#/errors';
import { WebMediaMetadata } from '#/metadata';

// --- [VALUES] --------------------------------------------------------------------------

const permit = Semaphore.makeUnsafe(1);

// --- [TYPES] ---------------------------------------------------------------------------

const tag = Schema.optionalKey(Schema.String).pipe(Schema.decodeTo(Schema.optionalKey(Schema.NonEmptyString), SchemaTransformation.transformOptional({ decode: Option.filter(String.isNonEmpty), encode: Function.identity })));
const stamp = Schema.optionalKey(Schema.String).pipe(
    Schema.decodeTo(
        Schema.optionalKey(Schema.String),
        SchemaTransformation.transformOptional({ decode: Option.flatMap((value) => Option.map(DateTime.makeZonedFromString(value.replace(/^(?<year>\d{4}):(?<month>\d{2}):(?<day>\d{2}) /v, '$<year>-$<month>-$<day>T').replace(/Z$/v, '+00:00')), DateTime.formatIsoZoned)), encode: Function.identity }),
    ),
);
const Tags = Schema.Struct({ Title: tag, Description: tag, Album: tag, Creator: tag, Copyright: tag, DateTimeOriginal: stamp, CreateDate: stamp, Make: tag, Model: tag, LensModel: tag, ProfileDescription: tag });
const Output = Schema.fromJsonString(
    Schema.Tuple([
        Tags.pipe(
            Schema.decodeTo(WebMediaMetadata, {
                decode: SchemaGetter.transform(({ DateTimeOriginal, CreateDate, Make, Model, LensModel, ...named }) => ({
                    ...Struct.renameKeys(named, { Title: 'title', Description: 'description', Album: 'album', Creator: 'creator', Copyright: 'copyright', ProfileDescription: 'profile' }),
                    ...UndefinedOr.map(DateTimeOriginal ?? CreateDate, (captured) => ({ captured })),
                    ...(Make !== undefined && Model !== undefined && { camera: { make: Make, model: Model, ...UndefinedOr.map(LensModel, (lens) => ({ lens })) } }),
                })),
                encode: SchemaGetter.forbiddenEncoding,
            }),
        ),
    ]),
);

class FileMetadata extends Context.Service<FileMetadata>()('@rasm/web-media/ingest/file-metadata/FileMetadata', {
    make: Effect.gen(function* () {
        const exiftool = yield* Effect.acquireRelease(Effect.tryPromise({ try: () => import('@uswriting/exiftool'), catch: WebMediaError.from({ _tag: 'Unavailable' }, '@uswriting/exiftool') }), ({ dispose }) => permit.withPermit(Effect.promise(dispose))).pipe(
            Scope.provide(yield* Effect.scope),
            Effect.cachedWithTTL((exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)),
        );
        const run = <A>(file: File, call: (loaded: Effect.Success<typeof exiftool>) => Promise<A>) =>
            Effect.flatMap(exiftool, (loaded) => permit.withPermit(Effect.uninterruptible(Effect.tryPromise({ try: () => call(loaded), catch: WebMediaError.from({ _tag: 'Unavailable' }, file.name) }))));
        const write = Effect.fn('FileMetadata.write')(function* (file: File, tags: ExifTags) {
            const result = yield* run(file, ({ writeMetadata }) => writeMetadata(file, tags, { fetch: fetchInterpreter, args: ['-m', '-q', '-q', '-if', 'Image::ExifTool::CanWrite($FileTypeExtension)'] }));
            return yield* Match.value(result).pipe(
                Match.when({ success: true }, ({ data }) => Effect.succeed(new File([data], file.name, { type: file.type, lastModified: file.lastModified }))),
                Match.when({ exitCode: 2 }, ({ error }) => WebMediaError.of({ _tag: 'Unsupported' }, file.name, error)),
                Match.orElse(({ error }) => WebMediaError.of({ _tag: 'Unreadable' }, file.name, error)),
            );
        });
        return {
            read: Effect.fn('FileMetadata.read')(function* (file: File) {
                const result = yield* run(file, ({ parseMetadata }) => parseMetadata(file, { fetch: fetchInterpreter, args: readArgs }));
                const unreadable = WebMediaError.from({ _tag: 'Unreadable' }, file.name);
                const [metadata] = result.success ? yield* Effect.mapError(decodeOutput(result.data), unreadable) : yield* unreadable(result.error);
                return metadata;
            }),
            write,
            strip: (file: File) => write(file, { 'Location:all': '', '*Serial*': '', 'MakerNotes:all': '' }),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const readArgs = ['-json', '-n', '-q', '-q', '-use', 'MWG', '-sep', ', ', '-api', 'StructFormat=JSONQ', '-api', 'QuickTimeUTC', ...Struct.keys(Tags.fields).map((name) => `-${name}`)];
const decodeOutput = Schema.decodeEffect(Output);
const fetchInterpreter = () =>
    import('#/ingest/interpreter-file').then(({ readFile }) => readFile()).then(({ buffer }) => new Response(buffer));

// --- [EXPORTS] -------------------------------------------------------------------------

export { FileMetadata };
