import type { PerlConvertible } from '@6over3/zeroperl-ts';
import { Array, Context, DateTime, Duration, Effect, Function, Layer, Option, Pool, Predicate, Record, Schema, SchemaGetter, SchemaTransformation, String, Struct, UndefinedOr } from 'effect';
import { WebMediaError } from '#/errors';
import { WebMediaMetadata } from '#/metadata';

// --- [VALUES] --------------------------------------------------------------------------

const textFields = { Title: 'title', Description: 'description', Album: 'album', Creator: 'creator', Copyright: 'copyright', ProfileDescription: 'colorProfile' } as const satisfies Record<string, keyof WebMediaMetadata>;

// --- [TYPES] ---------------------------------------------------------------------------

const stamp = Schema.optionalKey(Schema.String).pipe(
    Schema.decodeTo(
        Schema.optionalKey(Schema.String),
        SchemaTransformation.transformOptional({ decode: Option.flatMap((value) => Option.map(DateTime.makeZonedFromString(value.replace(/^(?<year>\d{4}):(?<month>\d{2}):(?<day>\d{2}) /v, '$<year>-$<month>-$<day>T').replace(/Z$/v, '+00:00')), DateTime.formatIsoZoned)), encode: Function.identity }),
    ),
);

const tag = Schema.optionalKey(Schema.String).pipe(Schema.decodeTo(Schema.optionalKey(Schema.NonEmptyString), SchemaTransformation.transformOptional({ decode: Option.filter(String.isNonEmpty), encode: Function.identity })));

const Tags = Schema.Struct({ ...Struct.Record(Struct.keys(textFields), tag), DateTimeOriginal: stamp, CreateDate: stamp, Make: tag, Model: tag, LensModel: tag });

const MetadataFromTags = Tags.pipe(
    Schema.decodeTo(WebMediaMetadata, {
        decode: SchemaGetter.transform(({ DateTimeOriginal, CreateDate, Make, Model, LensModel, ...textTags }) => ({
            ...Struct.renameKeys(textTags, textFields),
            ...UndefinedOr.map(DateTimeOriginal ?? CreateDate, (capturedAt) => ({ capturedAt })),
            ...(Make !== undefined && Model !== undefined && { camera: { make: Make, model: Model, ...UndefinedOr.map(LensModel, (lens) => ({ lens })) } }),
        })),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);

class FileMetadata extends Context.Service<FileMetadata>()('@rasm/web-media/ingest/file-metadata/FileMetadata', {
    make: Effect.gen(function* () {
        const interpreters = yield* Pool.makeWithTTL({ acquire: loadExifTool, min: 0, max: 1, timeToLive: Duration.infinity });
        const run = (subroutine: string, file: File, args: readonly PerlConvertible[]) =>
            Pool.use(interpreters, (interpreter) => {
                const { perl, files } = interpreter;
                const unreadable = WebMediaError.from({ _tag: 'Unreadable' }, file.name);
                const from = `/from${/\.[^.\/]+$/v.exec(file.name)?.[0] ?? ''}`;
                const to = '/to';
                files.addFile(from, file);
                const perlArguments = [from, to, ...args].map((value) => perl.toPerlValue(value));
                return Effect.tryPromise({ try: () => perl.call(subroutine, perlArguments, 'list'), catch: unreadable }).pipe(
                    Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => unreadable(perl.getLastError())),
                    Effect.onError(() => Pool.invalidate(interpreters, interpreter)),
                    Effect.map((perlResults) => {
                        const [refusal, ...results] = perlResults.map((value) => value.project());
                        [...perlArguments, ...perlResults].forEach((value) => value.dispose());
                        return { refusal, results, output: files.lookup(to) };
                    }),
                    Effect.filterOrFail(
                        ({ refusal }) => refusal === null,
                        ({ refusal }) => unreadable(refusal),
                    ),
                    Effect.ensuring(Effect.sync(() => [from, to].forEach((path) => files.removeFile(path)))),
                    Effect.uninterruptible,
                );
            });
        const write = Effect.fn('FileMetadata.write')(function* (file: File, tags: Record.ReadonlyRecord<string, string | number | boolean | readonly (string | number | boolean)[]>) {
            const { output } = yield* run(
                'write_tags',
                file,
                Record.toEntries(tags).flatMap(([name, value]) => [name, value === '' ? null : Array.ensure(value).map(globalThis.String)]),
            );
            return output?.type === 'file' && Predicate.isUint8Array(output.content) ? new File([new Uint8Array(output.content)], file.name, { type: file.type, lastModified: file.lastModified }) : yield* WebMediaError.of({ _tag: 'Unsupported' }, file.name);
        });
        return {
            read: Effect.fn('FileMetadata.read')(function* (file: File) {
                const { results } = yield* run('read_tags', file, Struct.keys(Tags.fields));
                return yield* Effect.mapError(describe(Object.fromEntries(Array.chunksOf(results, 2))), WebMediaError.from({ _tag: 'Unreadable' }, file.name));
            }),
            write,
            strip: (file: File) => write(file, { 'Location:all': '', '*Serial*': '', 'MakerNotes:all': '' }),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const describe = Schema.decodeUnknownEffect(MetadataFromTags);

const fetchInterpreter = () => import('#/ingest/interpreter-file').then(({ readFile }) => readFile()).then(({ buffer }) => new Response(buffer));

const loadExifTool = Effect.gen(function* () {
    const unavailable = WebMediaError.from({ _tag: 'Unavailable' }, '@6over3/zeroperl-ts');
    const { MemoryFileSystem, ZeroPerl } = yield* Effect.tryPromise({ try: () => import('@6over3/zeroperl-ts'), catch: unavailable });
    const files = new MemoryFileSystem({ '/': '' });
    const perl = yield* Effect.acquireRelease(Effect.tryPromise({ try: () => ZeroPerl.create({ fileSystem: files, fetch: fetchInterpreter }), catch: unavailable }), (interpreter) => Effect.sync(() => interpreter.dispose()));
    const { success, error } = yield* Effect.tryPromise({
        try: () =>
            perl.eval(`
use strict;
use warnings;
use Image::ExifTool;
use Image::ExifTool::MWG;

Image::ExifTool::MWG::Load();

sub read_tags {
    my ($from, $to, @names) = @_;
    my $tool = Image::ExifTool->new;
    my $tags = $tool->ImageInfo($from, @names, { PrintConv => 0, Duplicates => 0, QuickTimeUTC => 1 });
    my %texts = map { $_ => ref $$tags{$_} eq 'ARRAY' ? join(', ', @{$$tags{$_}}) : $$tags{$_} } keys %$tags;
    utf8::decode($_) for values %texts;
    return (scalar $tool->GetValue('Error'), map { $_ => "$texts{$_}" } grep { defined $texts{$_} && !ref $texts{$_} } @names);
}

sub write_tags {
    my ($from, $to, @tags) = @_;
    my $type = Image::ExifTool::ImageInfo($from, 'FileTypeExtension', { FastScan => 3 });
    return (undef, 0) unless Image::ExifTool::CanWrite($$type{FileTypeExtension});
    my $tool = Image::ExifTool->new;
    $tool->Options(IgnoreMinorErrors => 1);
    while (my ($name, $value) = splice @tags, 0, 2) {
        utf8::encode($_) for ref $value ? @$value : ();
        my ($set, $refusal) = $tool->SetNewValue($name => $value);
        return $refusal if $refusal && !$set;
    }
    $tool->WriteInfo($from, \\my $written) or return scalar $tool->GetValue('Error');
    open my $out, '>:raw', $to or return "$!";
    syswrite $out, $written;
    close $out;
    return (undef, 1);
}
`),
        catch: unavailable,
    });
    return success ? { perl, files } : yield* unavailable(error);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { FileMetadata };
