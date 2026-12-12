import { basename, extname, join, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Config, Console, Effect, FileSystem, Function, Match, Option, Schema } from 'effect';
import { CommandLine } from 'effect/process';
import { runSanitized } from '#/run-sanitized';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_EXPORT_OPTIONS_PATH = join('.config', 'xcode', 'ExportOptions.plist');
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

// --- [COMPOSITION] ---------------------------------------------------------------------

const pack = executor(
    Schema.Struct({
        exports: Schema.Array(ExportEntry)
            .annotate({ description: 'App archives packaged with ditto as .zip by default or exported and packaged as .dmg under release', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        products: Schema.Array(ProductEntry)
            .annotate({ description: 'SwiftPM executables signed and packaged with ditto as .zip', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        release: Schema.Boolean.annotate({ description: 'Exports Xcode apps with Developer ID ExportOptions into a .dmg and notarizes when ASC_API_* credentials are set', default: false }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
        exportOptions: Schema.String.annotate({ description: 'Path to ExportOptions.plist relative to the workspace root' }).pipe(Schema.optionalKey),
        outputs: executor.outputs,
        dryRun: executor.dryRun,
    }).annotate({
        description: 'Packages Xcode apps and SwiftPM executables using ditto (.zip by default, Developer ID .dmg under release) and runs codesign, notarytool, stapler, and syspolicy_check when ASC_API_KEY_P8, ASC_API_KEY_ID, and ASC_API_ISSUER_ID are set',
    }),
    function* ({ exports, products, release, exportOptions, dryRun, __unparsed__: words }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const notary = yield* release ? readNotaryCredentials : Effect.succeed({ _tag: 'Skipped' as const });
        yield* dryRun
            ? Effect.forEach(exports, ({ archive, outputDir, run: archiveRun }) => Console.log(`would package app (${release ? 'dmg' : 'zip'}) into ${outputDir}${archive === undefined ? '' : ` from ${archive}`}${archiveRun === undefined ? '' : ` via ${CommandLine.display(archiveRun)}`}`), { discard: true }).pipe(
                  Effect.andThen(Effect.forEach(products, ({ executable, folder }) => Console.log(`would package executable ${executable} into ${folder}`), { discard: true })),
                  Effect.andThen(
                      Match.value(notary).pipe(
                          Match.tag('Missing', ({ missing }) => Console.log(`dry-run notarization: ${missing.join(', ')} not set`)),
                          Match.orElse(() => Effect.void),
                      ),
                  ),
              )
            : Effect.gen(function* () {
                  const staging = yield* fs.makeTempDirectoryScoped();
                  const keyPath = join(staging, 'AuthKey.p8');
                  const committed = join(root, DEFAULT_EXPORT_OPTIONS_PATH);
                  const generated = join(staging, 'ExportOptions.plist');
                  const submitArgs = notary._tag === 'Ready' ? Option.some(['xcrun', 'notarytool', 'submit', '--wait', '--key', keyPath, '--key-id', notary.id, '--issuer', notary.issuer] as const) : Option.none();
                  if (notary._tag === 'Ready') {
                      yield* fs.writeFileString(keyPath, notary.secret, { mode: 0o600 });
                  }
                  const missingNotary = notary._tag === 'Missing' ? notary.missing.join(', ') : '';
                  const inherit = (argv: Array.NonEmptyReadonlyArray<string>) => run(argv, { cwd: root, stdout: 'inherit', stderr: 'inherit' });
                  const exportPlist = yield* release && exports.length > 0
                      ? Effect.asSome(
                            exportOptions === undefined
                                ? Effect.flatMap(fs.exists(committed), (present) => (present ? Effect.succeed(committed) : Effect.as(fs.writeFileString(generated, '<plist version="1.0"><dict><key>method</key><string>developer-id</string></dict></plist>'), generated)))
                                : Effect.succeed(resolve(root, exportOptions)),
                        )
                      : Effect.succeedNone;
                  yield* Effect.forEach(
                      exports,
                      Effect.fnUntraced(function* ({ archive, outputDir, run: archiveRun }, index) {
                          const archivePath = archive === undefined ? join(staging, `app-${index}.xcarchive`) : resolve(root, archive);
                          yield* archiveRun === undefined
                              ? Effect.filterOrFail(fs.exists(archivePath), Function.identity, () => new Cause.NoSuchElementError(`Archive ${archivePath} is absent; build with -c release first`))
                              : runSanitized(archive === undefined ? ([...archiveRun, '-archivePath', archivePath] as const) : archiveRun, { cwd: root, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' });
                          const application = (yield* run(['plutil', '-extract', 'ApplicationProperties.ApplicationPath', 'raw', '-n', '-o', '-', join(archivePath, 'Info.plist')], { cwd: root })).stdout.trim();
                          const folder = resolve(root, outputDir);
                          const bundle = basename(application);
                          const name = basename(application, extname(application));
                          const image = join(folder, `${name}.dmg`);
                          const zip = join(folder, `${name}.zip`);
                          const exported = join(staging, `export-${index}`);
                          const volume = join(staging, `volume-${index}`, name);
                          yield* fs.makeDirectory(folder, { recursive: true });
                          yield* Effect.all([fs.remove(image, { force: true }), fs.remove(zip, { force: true })], { concurrency: 'unbounded', discard: true });
                          yield* Option.match(exportPlist, {
                              onNone: () => run(['ditto', '-c', '-k', '--keepParent', join(archivePath, 'Products', application), zip, ...words], { cwd: root, stdout: 'inherit', stderr: 'inherit' }),
                              onSome: (plist) =>
                                  runSanitized(['xcodebuild', '-exportArchive', '-archivePath', archivePath, '-exportPath', exported, '-exportOptionsPlist', plist], { cwd: root, stdout: 'inherit', stderr: 'inherit' }).pipe(
                                      Effect.andThen(run(['ditto', join(exported, bundle), join(volume, bundle)], { cwd: root })),
                                      Effect.andThen(fs.symlink('/Applications', join(volume, 'Applications'))),
                                      Effect.andThen(inherit(['diskutil', 'image', 'create', 'from', '--volumeName', name, volume, image])),
                                      Effect.andThen(
                                          Option.match(submitArgs, {
                                              onNone: () => Console.log(`skipped notarization of ${image}: ${missingNotary} not set`),
                                              onSome: (submit) =>
                                                  inherit(['codesign', '--force', '--sign', 'Developer ID Application', '--timestamp', image]).pipe(
                                                      Effect.andThen(inherit([...submit, image])),
                                                      Effect.andThen(inherit(['xcrun', 'stapler', 'staple', image])),
                                                      Effect.andThen(inherit(['syspolicy_check', 'distribution', image])),
                                                  ),
                                          }),
                                      ),
                                  ),
                          });
                      }),
                      { discard: true },
                  );
                  yield* Effect.forEach(
                      products,
                      Effect.fnUntraced(function* ({ run: buildRun, executable, sign, folder }, index) {
                          yield* Effect.forEach(Array.fromNullishOr(buildRun), (argv) => runSanitized(argv, { cwd: root, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' }), { discard: true });
                          const outDir = resolve(root, folder);
                          const base = basename(executable);
                          const signed = join(staging, `product-${index}`, base);
                          const zip = join(outDir, `${base}.zip`);
                          yield* fs.makeDirectory(outDir, { recursive: true });
                          yield* fs.remove(zip, { force: true });
                          yield* run(['ditto', resolve(root, executable), signed], { cwd: root });
                          yield* inherit([...sign, '--sign', ...(Option.isNone(submitArgs) ? (['Apple Development'] as const) : (['Developer ID Application', '--timestamp'] as const)), signed]);
                          yield* inherit(['ditto', '-c', '-k', signed, zip, ...words]);
                          if (release) {
                              yield* submitArgs.pipe(Option.match({ onNone: () => Console.log(`skipped notarization of ${zip}: ${missingNotary} not set`), onSome: (submit) => inherit([...submit, zip]) }));
                          }
                      }),
                      { discard: true },
                  );
              });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { pack };
