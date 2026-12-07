import { basename, extname, join, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Cause, Config, Console, Effect, FileSystem, Option, Schema } from 'effect';
import { CommandLine } from 'effect/process';
import { runCommand } from '#/command';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_EXPORT_OPTIONS = '<plist version="1.0"><dict><key>method</key><string>developer-id</string></dict></plist>';
const DEFAULT_EXPORT_OPTIONS_PATH = join('.config', 'ExportOptions.plist');
const NOTARY_CREDENTIALS = ['ASC_API_KEY_P8', 'ASC_API_KEY_ID', 'ASC_API_ISSUER_ID'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const ExportEntry = Schema.Struct({
    archive: Schema.String.annotate({ description: 'Existing .xcarchive path relative to the workspace root, written by build -c release' }).pipe(Schema.optionalKey),
    outputDir: Schema.String.annotate({ description: 'Destination folder relative to the workspace root where the .zip or .dmg is written' }),
    run: Schema.String.pipe(Schema.NonEmptyArray, Schema.optionalKey).annotate({ description: 'xcodebuild archive invocation run when no prebuilt archive is supplied' }),
});

const ProductEntry = Schema.Struct({
    run: Schema.String.pipe(Schema.NonEmptyArray, Schema.optionalKey).annotate({ description: 'swift build invocation writing the executable product' }),
    executable: Schema.String.annotate({ description: 'Built executable path relative to the workspace root' }),
    sign: Schema.NonEmptyArray(Schema.String).annotate({ description: 'codesign invocation without --sign <identity> and file' }),
    folder: Schema.String.annotate({ description: 'Destination folder relative to the workspace root where the .zip is written' }),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const readNotaryCredentials = Effect.gen(function* () {
    const [secret, id, issuer] = yield* Effect.all([Config.option(Config.NonEmptyString(NOTARY_CREDENTIALS[0])), Config.option(Config.NonEmptyString(NOTARY_CREDENTIALS[1])), Config.option(Config.NonEmptyString(NOTARY_CREDENTIALS[2]))]);
    if (Option.isSome(secret) && Option.isSome(id) && Option.isSome(issuer)) {
        return { kind: 'ready' as const, secret: secret.value, id: id.value, issuer: issuer.value };
    }
    return {
        kind: 'missing' as const,
        missing: Iterator.zip([NOTARY_CREDENTIALS, [secret, id, issuer]])
            .filter(([, value]) => Option.isNone(value))
            .map(([name]) => name)
            .toArray(),
    };
});

const resolveExportOptions = Effect.fnUntraced(function* (cwd: string, staging: string, configured: string | undefined) {
    const fs = yield* FileSystem.FileSystem;
    if (configured !== undefined) {
        return resolve(cwd, configured);
    }
    const committed = join(cwd, DEFAULT_EXPORT_OPTIONS_PATH);
    if (yield* fs.exists(committed)) {
        return committed;
    }
    const generated = join(staging, 'ExportOptions.plist');
    yield* fs.writeFileString(generated, DEFAULT_EXPORT_OPTIONS);
    return generated;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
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
        const notary = release ? yield* readNotaryCredentials : undefined;
        if (dryRun) {
            yield* Effect.forEach(exports, ({ archive, outputDir, run: archiveRun }) => Console.log(`would package app (${release ? 'dmg' : 'zip'}) into ${outputDir}${archive === undefined ? '' : ` from ${archive}`}${archiveRun === undefined ? '' : ` via ${CommandLine.display(archiveRun)}`}`), { discard: true });
            yield* Effect.forEach(products, ({ executable, folder }) => Console.log(`would package executable ${executable} into ${folder}`), { discard: true });
            if (notary?.kind === 'missing') {
                yield* Console.log(`dry-run notarization: ${notary.missing.join(', ')} not set`);
            }
            return;
        }
        const staging = yield* fs.makeTempDirectoryScoped();
        const keyPath = join(staging, 'AuthKey.p8');
        if (notary?.kind === 'ready') {
            yield* fs.writeFileString(keyPath, notary.secret, { mode: 0o600 });
        }
        const submitArgs = notary?.kind === 'ready' ? (['xcrun', 'notarytool', 'submit', '--wait', '--key', keyPath, '--key-id', notary.id, '--issuer', notary.issuer] as const) : undefined;
        const missingNotary = notary?.kind === 'missing' ? notary.missing.join(', ') : '';
        const exportPlist = release && exports.length > 0 ? yield* resolveExportOptions(cwd, staging, exportOptions) : undefined;

        yield* Effect.forEach(
            exports,
            Effect.fnUntraced(function* ({ archive, outputDir, run: archiveRun }, index) {
                const archivePath = archive === undefined ? join(staging, `app-${index}.xcarchive`) : resolve(cwd, archive);
                if (archiveRun !== undefined) {
                    yield* runCommand(archive === undefined ? ([...archiveRun, '-archivePath', archivePath] as const) : archiveRun, { cwd, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' });
                } else if (!(yield* fs.exists(archivePath))) {
                    return yield* new Cause.NoSuchElementError(`Archive ${archivePath} is absent; build with -c release first`);
                }
                const application = (yield* run(['plutil', '-extract', 'ApplicationProperties.ApplicationPath', 'raw', '-n', '-o', '-', join(archivePath, 'Info.plist')], { cwd })).stdout.trim();
                const folder = resolve(cwd, outputDir);
                const bundle = basename(application);
                const name = basename(application, extname(application));
                const [image, zip] = [join(folder, `${name}.dmg`), join(folder, `${name}.zip`)];
                yield* fs.makeDirectory(folder, { recursive: true });
                yield* Effect.all([fs.remove(image, { force: true }), fs.remove(zip, { force: true })], { concurrency: 'unbounded', discard: true });
                if (!release || exportPlist === undefined) {
                    yield* run(['ditto', '-c', '-k', '--keepParent', join(archivePath, 'Products', application), zip, ...words], { cwd, stdout: 'inherit', stderr: 'inherit' });
                    return;
                }
                const exported = join(staging, `export-${index}`);
                const volume = join(staging, `volume-${index}`, name);
                yield* runCommand(['xcodebuild', '-exportArchive', '-archivePath', archivePath, '-exportPath', exported, '-exportOptionsPlist', exportPlist], { cwd, stdout: 'inherit', stderr: 'inherit' });
                yield* run(['ditto', join(exported, bundle), join(volume, bundle)], { cwd });
                yield* fs.symlink('/Applications', join(volume, 'Applications'));
                yield* run(['diskutil', 'image', 'create', 'from', '--volumeName', name, volume, image], { cwd, stdout: 'inherit', stderr: 'inherit' });
                if (submitArgs === undefined) {
                    yield* Console.log(`skipped notarization of ${image}: ${missingNotary} not set`);
                    return;
                }
                yield* run(['codesign', '--force', '--sign', 'Developer ID Application', '--timestamp', image], { cwd, stdout: 'inherit', stderr: 'inherit' });
                yield* run([...submitArgs, image], { cwd, stdout: 'inherit', stderr: 'inherit' });
                yield* run(['xcrun', 'stapler', 'staple', image], { cwd, stdout: 'inherit', stderr: 'inherit' });
                yield* run(['syspolicy_check', 'distribution', image], { cwd, stdout: 'inherit', stderr: 'inherit' });
            }),
            { discard: true },
        );

        yield* Effect.forEach(
            products,
            Effect.fnUntraced(function* ({ run: buildRun, executable, sign, folder }, index) {
                if (buildRun !== undefined) {
                    yield* runCommand(buildRun, { cwd, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' });
                }
                const outDir = resolve(cwd, folder);
                const base = basename(executable);
                const signed = join(staging, `product-${index}`, base);
                const zip = join(outDir, `${base}.zip`);
                yield* fs.makeDirectory(outDir, { recursive: true });
                yield* fs.remove(zip, { force: true });
                yield* run(['ditto', resolve(cwd, executable), signed], { cwd });
                const identity = submitArgs === undefined ? (['Apple Development'] as const) : (['Developer ID Application', '--timestamp'] as const);
                yield* run([...sign, '--sign', ...identity, signed], { cwd, stdout: 'inherit', stderr: 'inherit' });
                yield* run(['ditto', '-c', '-k', signed, zip, ...words], { cwd, stdout: 'inherit', stderr: 'inherit' });
                if (release) {
                    yield* submitArgs === undefined ? Console.log(`skipped notarization of ${zip}: ${missingNotary} not set`) : run([...submitArgs, zip], { cwd, stdout: 'inherit', stderr: 'inherit' });
                }
            }),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
