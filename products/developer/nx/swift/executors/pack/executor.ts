import { basename, extname, join, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Config, Console, Effect, FileSystem, Option, Record, Schema, String } from 'effect';
import { runSanitized } from '#/run-sanitized';

// --- [MODELS] --------------------------------------------------------------------------

class ExportEntry extends Schema.Opaque<ExportEntry>()(
    Schema.Struct({ archive: Schema.String.annotate({ description: 'Existing .xcarchive path relative to the workspace root, written by the archive target' }), outputDir: Schema.String.annotate({ description: 'Destination folder relative to the workspace root where the .zip or .dmg is written' }) }),
) {}

class ProductEntry extends Schema.Opaque<ProductEntry>()(
    Schema.Struct({
        run: Schema.String.pipe(Schema.NonEmptyArray, Schema.optionalKey).annotate({ description: 'swift build invocation writing the executable product' }),
        executable: Schema.String.annotate({ description: 'Built executable path relative to the workspace root' }),
        sign: Schema.NonEmptyArray(Schema.String).annotate({ description: 'codesign invocation without --sign <identity> and file' }),
        folder: Schema.String.annotate({ description: 'Destination folder relative to the workspace root where the .zip is written' }),
    }),
) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const pack = executor(
    Schema.Struct({
        exports: executor.defaulted(Schema.Array(ExportEntry), [], 'App archives packaged with ditto as .zip by default or exported and packaged as .dmg under release'),
        products: executor.defaulted(Schema.Array(ProductEntry), [], 'SwiftPM executables signed and packaged with ditto as .zip'),
        release: executor.defaulted(Schema.Boolean, false, 'Exports Xcode apps with Developer ID ExportOptions into a .dmg and notarizes when ASC_API_* credentials are set'),
        exportOptions: Schema.String.annotate({ description: 'Path to ExportOptions.plist relative to the workspace root, Developer ID export options written when absent' }).pipe(Schema.optionalKey),
        outputs: executor.outputs,
        dryRun: executor.dryRun,
    }).annotate({ description: 'Packages Xcode apps and SwiftPM executables using ditto (.zip by default, Developer ID .dmg under release) and runs codesign, notarytool, stapler, and syspolicy_check when ASC_API_KEY_P8, ASC_API_KEY_ID, and ASC_API_ISSUER_ID are set' }),
    function* ({ exports, products, release, exportOptions, dryRun, __unparsed__: words }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const credentials = yield* Config.all({ ASC_API_KEY_P8: Config.option(Config.NonEmptyString('ASC_API_KEY_P8')), ASC_API_KEY_ID: Config.option(Config.NonEmptyString('ASC_API_KEY_ID')), ASC_API_ISSUER_ID: Config.option(Config.NonEmptyString('ASC_API_ISSUER_ID')) });
        const missingNotary = release ? Record.keys(Record.filter(credentials, Option.isNone)).join(', ') : '';
        yield* dryRun
            ? Effect.forEach(exports, ({ archive, outputDir }) => Console.log(`would package app (${release ? 'dmg' : 'zip'}) into ${outputDir} from ${archive}`), { discard: true }).pipe(
                  Effect.andThen(Effect.forEach(products, ({ executable, folder }) => Console.log(`would package executable ${executable} into ${folder}`), { discard: true })),
                  Effect.andThen(String.isNonEmpty(missingNotary) ? Console.log(`dry-run notarization: ${missingNotary} not set`) : Effect.void),
              )
            : Effect.gen(function* () {
                  const staging = yield* Effect.cached(fs.makeTempDirectoryScoped());
                  const submitArgs = yield* release
                      ? Option.all(credentials).pipe(
                            Option.map(
                                Effect.fnUntraced(function* ({ ASC_API_KEY_P8, ASC_API_KEY_ID, ASC_API_ISSUER_ID }) {
                                    const keyPath = join(yield* staging, 'AuthKey.p8');
                                    yield* fs.writeFileString(keyPath, ASC_API_KEY_P8, { mode: 0o600 });
                                    return ['xcrun', 'notarytool', 'submit', '--wait', '--key', keyPath, '--key-id', ASC_API_KEY_ID, '--issuer', ASC_API_ISSUER_ID] as const;
                                }),
                            ),
                            Effect.transposeOption,
                        )
                      : Effect.succeedNone;
                  const inherit = (argv: Array.NonEmptyReadonlyArray<string>) => run(argv, { cwd: root, stdout: 'inherit', stderr: 'inherit' });
                  const exportPlist = yield* release && exports.length > 0
                      ? Effect.asSome(
                            exportOptions === undefined
                                ? Effect.flatMap(staging, (folder) => {
                                      const generated = join(folder, 'ExportOptions.plist');
                                      return Effect.as(fs.writeFileString(generated, '<plist version="1.0"><dict><key>method</key><string>developer-id</string></dict></plist>'), generated);
                                  })
                                : Effect.succeed(resolve(root, exportOptions)),
                        )
                      : Effect.succeedNone;
                  yield* Effect.forEach(
                      exports,
                      Effect.fnUntraced(function* ({ archive, outputDir }) {
                          const archivePath = resolve(root, archive);
                          const application = (yield* run(['plutil', '-extract', 'ApplicationProperties.ApplicationPath', 'raw', '-n', '-o', '-', join(archivePath, 'Info.plist')], { cwd: root })).stdout.trim();
                          const folder = resolve(root, outputDir);
                          const bundle = basename(application);
                          const name = basename(application, extname(application));
                          yield* fs.makeDirectory(folder, { recursive: true });
                          const stage = yield* fs.makeTempDirectoryScoped({ directory: folder });
                          const output = join(stage, `${name}.${release ? 'dmg' : 'zip'}`);
                          const exported = join(stage, 'export');
                          const volume = join(stage, 'volume', name);
                          yield* Option.match(exportPlist, {
                              onNone: () => run(['ditto', '-c', '-k', '--keepParent', join(archivePath, 'Products', application), output, ...words], { cwd: root, stdout: 'inherit', stderr: 'inherit' }),
                              onSome: (plist) =>
                                  runSanitized(['xcodebuild', '-exportArchive', '-archivePath', archivePath, '-exportPath', exported, '-exportOptionsPlist', plist], { cwd: root, stdout: 'inherit', stderr: 'inherit' }).pipe(
                                      Effect.andThen(run(['ditto', join(exported, bundle), join(volume, bundle)], { cwd: root })),
                                      Effect.andThen(fs.symlink('/Applications', join(volume, 'Applications'))),
                                      Effect.andThen(inherit(['diskutil', 'image', 'create', 'from', '--volumeName', name, volume, output])),
                                      Effect.andThen(
                                          Option.match(submitArgs, {
                                              onNone: () => Console.log(`skipped notarization of ${join(folder, basename(output))}: ${missingNotary} not set`),
                                              onSome: (submit) =>
                                                  inherit(['codesign', '--force', '--sign', 'Developer ID Application', '--timestamp', output]).pipe(
                                                      Effect.andThen(inherit([...submit, output])),
                                                      Effect.andThen(inherit(['xcrun', 'stapler', 'staple', output])),
                                                      Effect.andThen(inherit(['syspolicy_check', 'distribution', output])),
                                                  ),
                                          }),
                                      ),
                                  ),
                          });
                          yield* fs.rename(output, join(folder, basename(output)));
                      }, Effect.scoped),
                      { discard: true },
                  );
                  yield* Effect.forEach(
                      products,
                      Effect.fnUntraced(function* ({ run: buildRun, executable, sign, folder }) {
                          yield* Effect.forEach(Array.fromNullishOr(buildRun), (argv) => runSanitized(argv, { cwd: root, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' }), { discard: true });
                          const outDir = resolve(root, folder);
                          const base = basename(executable);
                          yield* fs.makeDirectory(outDir, { recursive: true });
                          const stage = yield* fs.makeTempDirectoryScoped({ directory: outDir });
                          const signed = join(stage, base);
                          const zip = join(stage, `${base}.zip`);
                          yield* run(['ditto', resolve(root, executable), signed], { cwd: root });
                          yield* inherit([...sign, '--sign', ...(Option.isNone(submitArgs) ? (['Apple Development'] as const) : (['Developer ID Application', '--timestamp'] as const)), signed]);
                          yield* inherit(['ditto', '-c', '-k', signed, zip, ...words]);
                          yield* release ? Option.match(submitArgs, { onNone: () => Console.log(`skipped notarization of ${join(outDir, basename(zip))}: ${missingNotary} not set`), onSome: (submit) => inherit([...submit, zip]) }) : Effect.void;
                          yield* fs.rename(zip, join(outDir, basename(zip)));
                      }, Effect.scoped),
                      { discard: true },
                  );
              });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { pack };
