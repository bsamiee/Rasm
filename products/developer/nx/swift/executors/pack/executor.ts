import { basename, extname, join, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { type Array, Cause, Config, Console, Effect, FileSystem, Function, Match, Option, Schema } from 'effect';
import { CommandLine } from 'effect/process';
import { runCommand } from '#/command';

// --- [TYPES] ---------------------------------------------------------------------------

interface PackContext {
    readonly cwd: string;
    readonly staging: string;
    readonly words: readonly string[];
    readonly release: boolean;
    readonly exportPlist: string | undefined;
    readonly submitArgs: Array.NonEmptyReadonlyArray<string> | undefined;
    readonly missingNotary: string;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_EXPORT_OPTIONS = '<plist version="1.0"><dict><key>method</key><string>developer-id</string></dict></plist>';
const DEFAULT_EXPORT_OPTIONS_PATH = join('.config', 'ExportOptions.plist');
const NOTARY_CREDENTIALS = ['ASC_API_KEY_P8', 'ASC_API_KEY_ID', 'ASC_API_ISSUER_ID'] as const;

// --- [MODELS] --------------------------------------------------------------------------

class ExportEntry extends Schema.Opaque<ExportEntry>()(
    Schema.Struct({
        archive: Schema.String.annotate({ description: 'Existing .xcarchive path relative to the workspace root, written by build -c release' }).pipe(Schema.optionalKey),
        outputDir: Schema.String.annotate({ description: 'Destination folder relative to the workspace root where the .zip or .dmg is written' }),
        run: Schema.String.pipe(Schema.NonEmptyArray, Schema.optionalKey).annotate({ description: 'xcodebuild archive invocation run when no prebuilt archive is supplied' }),
    }),
) {}

class ProductEntry extends Schema.Opaque<ProductEntry>()(
    Schema.Struct({
        run: Schema.String.pipe(Schema.NonEmptyArray, Schema.optionalKey).annotate({ description: 'swift build invocation writing the executable product' }),
        executable: Schema.String.annotate({ description: 'Built executable path relative to the workspace root' }),
        sign: Schema.NonEmptyArray(Schema.String).annotate({ description: 'codesign invocation without --sign <identity> and file' }),
        folder: Schema.String.annotate({ description: 'Destination folder relative to the workspace root where the .zip is written' }),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const readNotaryCredentials = Effect.gen(function* () {
    const [secret, id, issuer] = yield* Effect.all([Config.option(Config.NonEmptyString(NOTARY_CREDENTIALS[0])), Config.option(Config.NonEmptyString(NOTARY_CREDENTIALS[1])), Config.option(Config.NonEmptyString(NOTARY_CREDENTIALS[2]))]);
    return Option.match(Option.all([secret, id, issuer]), {
        onSome: ([key, keyId, issuerId]) => ({ _tag: 'Ready' as const, secret: key, id: keyId, issuer: issuerId }),
        onNone: () => ({
            _tag: 'Missing' as const,
            missing: Iterator.zip([NOTARY_CREDENTIALS, [secret, id, issuer]])
                .filter(([, value]) => Option.isNone(value))
                .map(([name]) => name)
                .toArray(),
        }),
    });
});

const resolveExportOptions = Effect.fnUntraced(function* (cwd: string, staging: string, configured: string | undefined) {
    const fs = yield* FileSystem.FileSystem;
    const [committed, generated] = [join(cwd, DEFAULT_EXPORT_OPTIONS_PATH), join(staging, 'ExportOptions.plist')];
    const fallback = Effect.flatMap(fs.exists(committed), (present) => (present ? Effect.succeed(committed) : Effect.as(fs.writeFileString(generated, DEFAULT_EXPORT_OPTIONS), generated)));
    return yield* configured === undefined ? fallback : Effect.succeed(resolve(cwd, configured));
});

const exportReleaseImage = Effect.fnUntraced(function* ({ cwd, staging, submitArgs, missingNotary }: PackContext, archivePath: string, application: string, image: string, index: number, exportPlist: string) {
    const fs = yield* FileSystem.FileSystem;
    const inherit = (argv: Array.NonEmptyReadonlyArray<string>) => run(argv, { cwd, stdout: 'inherit', stderr: 'inherit' });
    const [bundle, name] = [basename(application), basename(application, extname(application))];
    const [exported, volume] = [join(staging, `export-${index}`), join(staging, `volume-${index}`, name)];
    yield* runCommand(['xcodebuild', '-exportArchive', '-archivePath', archivePath, '-exportPath', exported, '-exportOptionsPlist', exportPlist], { cwd, stdout: 'inherit', stderr: 'inherit' });
    yield* run(['ditto', join(exported, bundle), join(volume, bundle)], { cwd });
    yield* fs.symlink('/Applications', join(volume, 'Applications'));
    yield* inherit(['diskutil', 'image', 'create', 'from', '--volumeName', name, volume, image]);
    yield* submitArgs === undefined
        ? Console.log(`skipped notarization of ${image}: ${missingNotary} not set`)
        : inherit(['codesign', '--force', '--sign', 'Developer ID Application', '--timestamp', image]).pipe(Effect.andThen(inherit([...submitArgs, image])), Effect.andThen(inherit(['xcrun', 'stapler', 'staple', image])), Effect.andThen(inherit(['syspolicy_check', 'distribution', image])));
});

const exportApp = (context: PackContext) =>
    Effect.fnUntraced(function* ({ archive, outputDir, run: archiveRun }: ExportEntry, index: number) {
        const fs = yield* FileSystem.FileSystem;
        const { cwd, staging, words, release, exportPlist } = context;
        const archivePath = archive === undefined ? join(staging, `app-${index}.xcarchive`) : resolve(cwd, archive);
        yield* archiveRun === undefined
            ? Effect.filterOrFail(fs.exists(archivePath), Function.identity, () => new Cause.NoSuchElementError(`Archive ${archivePath} is absent; build with -c release first`))
            : runCommand(archive === undefined ? ([...archiveRun, '-archivePath', archivePath] as const) : archiveRun, { cwd, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' });
        const application = (yield* run(['plutil', '-extract', 'ApplicationProperties.ApplicationPath', 'raw', '-n', '-o', '-', join(archivePath, 'Info.plist')], { cwd })).stdout.trim();
        const [folder, name] = [resolve(cwd, outputDir), basename(application, extname(application))];
        const [image, zip] = [join(folder, `${name}.dmg`), join(folder, `${name}.zip`)];
        yield* fs.makeDirectory(folder, { recursive: true });
        yield* Effect.all([fs.remove(image, { force: true }), fs.remove(zip, { force: true })], { concurrency: 'unbounded', discard: true });
        yield* release && exportPlist !== undefined ? exportReleaseImage(context, archivePath, application, image, index, exportPlist) : run(['ditto', '-c', '-k', '--keepParent', join(archivePath, 'Products', application), zip, ...words], { cwd, stdout: 'inherit', stderr: 'inherit' });
    });

const packageProduct = ({ cwd, staging, words, release, submitArgs, missingNotary }: PackContext) =>
    Effect.fnUntraced(function* ({ run: buildRun, executable, sign, folder }: ProductEntry, index: number) {
        const fs = yield* FileSystem.FileSystem;
        const inherit = (argv: Array.NonEmptyReadonlyArray<string>) => run(argv, { cwd, stdout: 'inherit', stderr: 'inherit' });
        yield* buildRun === undefined ? Effect.void : runCommand(buildRun, { cwd, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' });
        const [outDir, base] = [resolve(cwd, folder), basename(executable)];
        const [signed, zip] = [join(staging, `product-${index}`, base), join(outDir, `${base}.zip`)];
        yield* fs.makeDirectory(outDir, { recursive: true });
        yield* fs.remove(zip, { force: true });
        yield* run(['ditto', resolve(cwd, executable), signed], { cwd });
        yield* inherit([...sign, '--sign', ...(submitArgs === undefined ? (['Apple Development'] as const) : (['Developer ID Application', '--timestamp'] as const)), signed]);
        yield* inherit(['ditto', '-c', '-k', signed, zip, ...words]);
        const notarize = () => (submitArgs === undefined ? Console.log(`skipped notarization of ${zip}: ${missingNotary} not set`) : inherit([...submitArgs, zip]));
        yield* release ? notarize() : Effect.void;
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const packSwift = executor(
    Schema.Struct({
        exports: Schema.Array(ExportEntry)
            .annotate({ description: 'App archives packaged with ditto as .zip by default or exported and packaged as .dmg under release', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        products: Schema.Array(ProductEntry)
            .annotate({ description: 'SwiftPM executables signed and packaged with ditto as .zip', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        release: Schema.Boolean.annotate({ description: 'Exports Xcode apps with Developer ID ExportOptions into a .dmg and notarizes when ASC_API_* credentials are set', default: false }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
        exportOptions: Schema.String.annotate({ description: 'Path to ExportOptions.plist relative to the workspace root' }).pipe(Schema.optionalKey),
        outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Paths the target outputs name as {options.outputs.<n>}' }),
        dryRun: Schema.Boolean.annotate({ description: 'Previews packaging and notarization steps without writing files, default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
    }).annotate({
        description: 'Packages Xcode apps and SwiftPM executables using ditto (.zip by default, Developer ID .dmg under release) and runs codesign, notarytool, stapler, and syspolicy_check when ASC_API_KEY_P8, ASC_API_KEY_ID, and ASC_API_ISSUER_ID are set',
    }),
    function* ({ exports, products, release, exportOptions, dryRun, __unparsed__: words }, { root: cwd }) {
        const fs = yield* FileSystem.FileSystem;
        const notary = yield* release ? readNotaryCredentials : Effect.succeed({ _tag: 'Skipped' as const });
        const preview = () =>
            Effect.forEach(exports, ({ archive, outputDir, run: archiveRun }) => Console.log(`would package app (${release ? 'dmg' : 'zip'}) into ${outputDir}${archive === undefined ? '' : ` from ${archive}`}${archiveRun === undefined ? '' : ` via ${CommandLine.display(archiveRun)}`}`), { discard: true }).pipe(
                Effect.andThen(Effect.forEach(products, ({ executable, folder }) => Console.log(`would package executable ${executable} into ${folder}`), { discard: true })),
                Effect.andThen(
                    Match.value(notary).pipe(
                        Match.tag('Missing', ({ missing }) => Console.log(`dry-run notarization: ${missing.join(', ')} not set`)),
                        Match.orElse(() => Effect.void),
                    ),
                ),
            );
        const execute = Effect.fnUntraced(function* () {
            const staging = yield* fs.makeTempDirectoryScoped();
            const keyPath = join(staging, 'AuthKey.p8');
            yield* notary._tag === 'Ready' ? fs.writeFileString(keyPath, notary.secret, { mode: 0o600 }) : Effect.void;
            const submitArgs: Array.NonEmptyReadonlyArray<string> | undefined = notary._tag === 'Ready' ? ['xcrun', 'notarytool', 'submit', '--wait', '--key', keyPath, '--key-id', notary.id, '--issuer', notary.issuer] : undefined;
            const missingNotary = notary._tag === 'Missing' ? notary.missing.join(', ') : '';
            const exportPlist = yield* release && exports.length > 0 ? resolveExportOptions(cwd, staging, exportOptions) : Effect.undefined;
            const context: PackContext = { cwd, staging, words, release, exportPlist, submitArgs, missingNotary };
            yield* Effect.forEach(exports, exportApp(context), { discard: true });
            yield* Effect.forEach(products, packageProduct(context), { discard: true });
        });
        yield* dryRun ? preview() : execute();
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { packSwift };
