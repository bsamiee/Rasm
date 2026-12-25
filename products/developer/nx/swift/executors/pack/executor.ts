import { basename, dirname, extname, join, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { runProcess } from '@rasm/process/run';
import { Array, Config, Effect, FileSystem, Option, Record, Schema, UndefinedOr } from 'effect';
import { runDeveloperTool } from '#/run-developer-tool';

// --- [TYPES] ---------------------------------------------------------------------------

const ExportEntry = Schema.Struct({ archive: Schema.String.annotate({ description: 'Existing .xcarchive path relative to the workspace root, written by the archive target' }), outputDir: Schema.String.annotate({ description: 'Destination folder relative to the workspace root where the .zip or .dmg is written' }) });

const ProductEntry = Schema.Struct({
    run: Schema.String.pipe(Schema.NonEmptyArray, Schema.optionalKey).annotate({ description: 'swift build invocation writing the executable product' }),
    executable: Schema.String.annotate({ description: 'Built executable path relative to the workspace root' }),
    sign: Schema.NonEmptyArray(Schema.String).annotate({ description: 'codesign invocation without --sign <identity> and file' }),
    folder: Schema.String.annotate({ description: 'Destination folder relative to the workspace root where the .zip is written' }),
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const pack = executor(
    Schema.Struct({
        exports: executor.defaulted(Schema.Array(ExportEntry), [], 'App archives packaged with ditto as .zip by default or exported and packaged as .dmg under release'),
        products: executor.defaulted(Schema.Array(ProductEntry), [], 'SwiftPM executables signed and packaged with ditto as .zip'),
        release: executor.defaulted(Schema.Boolean, false, 'Exports Developer ID apps into disk images and requires notarization for each release archive'),
        exportOptions: Schema.String.annotate({ description: 'Path to ExportOptions.plist relative to the workspace root, Developer ID export options written when absent' }).pipe(Schema.optionalKey),
        outputs: executor.outputs,
    }).annotate({ description: 'Packages Xcode apps and SwiftPM executables using ditto (.zip by default, Developer ID .dmg under release) and notarizes release archives with ASC_API_KEY_P8, ASC_API_KEY_ID, and ASC_API_ISSUER_ID' }),
    function* ({ exports, products, release, exportOptions, __unparsed__: words }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const inherit = (argv: Array.NonEmptyReadonlyArray<string>) => runProcess(argv, { cwd: root, stdout: 'inherit', stderr: 'inherit' });
        const releaseContext = yield* release
            ? Effect.asSome(
                  Effect.gen(function* () {
                      const { ASC_API_KEY_P8, ASC_API_KEY_ID, ASC_API_ISSUER_ID } = yield* Config.all({ ASC_API_KEY_P8: Config.NonEmptyString('ASC_API_KEY_P8'), ASC_API_KEY_ID: Config.NonEmptyString('ASC_API_KEY_ID'), ASC_API_ISSUER_ID: Config.NonEmptyString('ASC_API_ISSUER_ID') });
                      const folder = yield* fs.makeTempDirectoryScoped();
                      const keyPath = join(folder, 'AuthKey.p8');
                      yield* fs.writeFileString(keyPath, ASC_API_KEY_P8, { mode: 0o600 });
                      const plist = yield* exports.length === 0
                          ? Effect.succeed('')
                          : UndefinedOr.match(exportOptions, {
                                onDefined: (at) => Effect.succeed(resolve(root, at)),
                                onUndefined: () => {
                                    const generated = join(folder, 'ExportOptions.plist');
                                    return Effect.as(fs.writeFileString(generated, '<plist version="1.0"><dict><key>method</key><string>developer-id</string></dict></plist>'), generated);
                                },
                            });
                      return { plist, submit: ['xcrun', 'notarytool', 'submit', '--wait', '--key', keyPath, '--key-id', ASC_API_KEY_ID, '--issuer', ASC_API_ISSUER_ID] as const };
                  }),
              )
            : Effect.succeedNone;
        const delivered = yield* Effect.forEach(
            exports,
            Effect.fnUntraced(function* ({ archive, outputDir }) {
                const archivePath = resolve(root, archive);
                const application = (yield* runProcess(['plutil', '-extract', 'ApplicationProperties.ApplicationPath', 'raw', '-n', '-o', '-', join(archivePath, 'Info.plist')], { cwd: root })).stdout.trim();
                const folder = resolve(root, outputDir);
                const bundle = basename(application);
                const name = basename(application, extname(application));
                yield* fs.makeDirectory(folder, { recursive: true });
                const stage = yield* fs.makeTempDirectoryScoped({ directory: folder });
                const output = join(stage, `${name}.${release ? 'dmg' : 'zip'}`);
                const exported = join(stage, 'export');
                const volume = join(stage, 'volume', name);
                yield* Option.match(releaseContext, {
                    onNone: () => inherit(['ditto', '-c', '-k', '--keepParent', join(archivePath, 'Products', application), output, ...words]),
                    onSome: ({ plist, submit }) =>
                        runDeveloperTool(['xcodebuild', '-exportArchive', '-archivePath', archivePath, '-exportPath', exported, '-exportOptionsPlist', plist], { cwd: root, stdout: 'inherit', stderr: 'inherit' }).pipe(
                            Effect.andThen(runProcess(['ditto', join(exported, bundle), join(volume, bundle)], { cwd: root })),
                            Effect.andThen(fs.symlink('/Applications', join(volume, 'Applications'))),
                            Effect.andThen(inherit(['diskutil', 'image', 'create', 'from', '--volumeName', name, volume, output])),
                            Effect.andThen(inherit(['codesign', '--force', '--sign', 'Developer ID Application', '--timestamp', output])),
                            Effect.andThen(inherit([...submit, output])),
                            Effect.andThen(inherit(['xcrun', 'stapler', 'staple', output])),
                            Effect.andThen(inherit(['syspolicy_check', 'distribution', output])),
                        ),
                });
                const destination = join(folder, basename(output));
                yield* fs.rename(output, destination);
                return destination;
            }, Effect.scoped),
        );
        yield* Effect.forEach(
            Record.toEntries(Array.groupBy(delivered, (file) => join(dirname(file), `*${extname(file)}`))),
            Effect.fnUntraced(function* ([pattern, files]) {
                const held = yield* fs.glob(basename(pattern), { root: dirname(pattern) });
                yield* Effect.forEach(
                    Array.difference(
                        held,
                        files.map((file) => basename(file)),
                    ),
                    (file) => fs.remove(join(dirname(pattern), file), { force: true }),
                    { discard: true },
                );
            }),
            { discard: true },
        );
        yield* Effect.forEach(
            products,
            Effect.fnUntraced(function* ({ run, executable, sign, folder }) {
                yield* Effect.forEach(Array.fromNullishOr(run), (argv) => runDeveloperTool(argv, { cwd: root, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' }), { discard: true });
                const outDir = resolve(root, folder);
                const base = basename(executable);
                yield* fs.makeDirectory(outDir, { recursive: true });
                const stage = yield* fs.makeTempDirectoryScoped({ directory: outDir });
                const signed = join(stage, base);
                const zip = join(stage, `${base}.zip`);
                yield* runProcess(['ditto', resolve(root, executable), signed], { cwd: root });
                yield* inherit([...sign, '--sign', ...(Option.isNone(releaseContext) ? (['Apple Development'] as const) : (['Developer ID Application', '--timestamp'] as const)), signed]);
                yield* inherit(['ditto', '-c', '-k', signed, zip, ...words]);
                yield* Option.match(releaseContext, { onNone: () => Effect.void, onSome: ({ submit }) => inherit([...submit, zip]) });
                yield* fs.rename(zip, join(outDir, basename(zip)));
            }, Effect.scoped),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { pack };
