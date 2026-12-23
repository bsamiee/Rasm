import { basename, dirname, join, posix, resolve } from 'node:path';
import { gunzipSync, gzipSync } from 'node:zlib';
import { detectPackageManager } from '@nx/devkit';
import { install } from '@rasm/nx/delivery/install';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Effect, FileSystem, Formatter, Record, Schema, Stream } from 'effect';
import { Tar } from 'effect/encoding';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const pack = executor(
    Schema.Struct({
        outputPath: Schema.NonEmptyString.annotate({ description: 'Workspace-relative tarball, replaced in one rename by the finished archive' }),
        published: executor.defaulted(Schema.Record(Schema.String, Schema.Unknown), {}, 'Manifest fields the archive states otherwise than package.json, each reference resolved, which key the archive and a dry run prints'),
        assets: executor.defaulted(Schema.Record(Schema.String, Schema.String), {}, 'Package-relative folders archived whole, each from the workspace-relative folder it names'),
    }).annotate({ description: 'Packs a workspace package into a tarball using the workspace package manager' }),
    function* ({ outputPath, published, assets, dryRun, __unparsed__ }, { root, project }) {
        yield* dryRun ? Cause.done(`would pack: ${outputPath} publishing ${Formatter.formatJson(published, { space: 4 })}`) : Effect.void;
        const fs = yield* FileSystem.FileSystem;
        const destination = resolve(root, outputPath);
        const directory = dirname(destination);
        yield* fs.makeDirectory(directory, { recursive: true });
        const staging = yield* fs.makeTempDirectoryScoped({ directory, prefix: `.${basename(destination)}-` });
        const manager = detectPackageManager(root);
        const command = { npm: ['pack', '--pack-destination', staging], pnpm: ['pack', '--pack-destination', staging], bun: ['pm', 'pack', '--destination', staging], yarn: ['pack', '--out', join(staging, 'package.tgz')] }[manager];
        yield* run([manager, ...command, ...__unparsed__], { cwd: resolve(root, project.data.root), stdout: 'inherit', stderr: 'inherit' });
        const packed = yield* Effect.flatMap(fs.readDirectory(staging), ([name]) => Effect.fromNullishOr(name)).pipe(Effect.mapBoth({ onSuccess: (name) => join(staging, name), onFailure: (cause) => new Cause.UnknownError(cause, `${manager} ${command[0]} wrote no tarball of ${project.name}`) }));
        const added = yield* Effect.forEach(Record.toEntries(assets), ([folder, source]) =>
            Effect.flatMap(
                install.files(resolve(root, source)),
                Effect.forEach((file) => Effect.map(fs.readFile(resolve(root, source, file)), (content) => Tar.file(posix.join('package', folder, file), content)), { concurrency: 'unbounded' }),
            ),
        ).pipe(Effect.map(Array.flatten));
        yield* Array.match(added, {
            onEmpty: () => Effect.void,
            onNonEmpty: (entries) =>
                Stream.fromIterable(entries).pipe(
                    Stream.pipeThroughChannel(Tar.encode({ omitEndOfArchive: true })),
                    Stream.concat(
                        fs.readFile(packed).pipe(
                            Effect.map((archive) => gunzipSync(archive)),
                            Stream.fromEffect,
                        ),
                    ),
                    Stream.mkUint8Array,
                    Effect.flatMap((archive) => fs.writeFile(packed, gzipSync(archive))),
                ),
        });
        yield* fs.rename(packed, destination);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { pack };
