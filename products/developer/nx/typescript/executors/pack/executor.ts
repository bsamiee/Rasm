import { cp } from 'node:fs/promises';
import { basename, join, resolve } from 'node:path';
import { detectPackageManager, readJsonFile, writeJsonFile } from '@nx/devkit';
import { install } from '@rasm/nx/delivery/install';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Boolean, Cause, Effect, FileSystem, Formatter, Predicate, Record, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Metadata = Schema.fromJsonString(Schema.Struct({ license: Schema.optionalKey(Schema.String), repository: Schema.optionalKey(Schema.Union([Schema.String, Schema.JsonObject])) }));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const pack = executor(
    Schema.Struct({ outputPath: Schema.NonEmptyString.annotate({ description: 'Workspace-relative tarball the finished archive replaces at once' }), outDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Package-relative directory of compiled modules' }) }).annotate({
        description: 'Packs a workspace package into a tarball using the workspace package manager',
    }),
    function* ({ outputPath, outDir, __unparsed__ }, { root, project }) {
        const fs = yield* FileSystem.FileSystem;
        const directory = project.data.root;
        const source = resolve(root, directory);
        const cwd = yield* fs.makeTempDirectoryScoped();
        yield* Effect.tryPromise({ try: () => cp(source, cwd, { recursive: true, filter: (at) => basename(at) !== 'node_modules' }), catch: (cause) => new Cause.UnknownError(cause, `Failed to stage ${project.name}`) });
        const workspace = join(root, NxWorkspace.MANIFESTS[1]);
        yield* fs.symlink(workspace, join(cwd, NxWorkspace.MANIFESTS[1])).pipe(Effect.when(fs.exists(workspace)));
        const licenses = yield* fs.glob('[Ll][Ii][Cc][Ee][Nn][CScs][Ee]*', { root });
        yield* Effect.forEach(licenses, (file) => fs.copyFile(join(root, file), join(cwd, file)).pipe(Effect.when(Effect.map(fs.exists(join(cwd, file)), Boolean.not))));
        const modules = join(source, 'node_modules');
        yield* fs.symlink(modules, join(cwd, 'node_modules')).pipe(Effect.when(fs.exists(modules)));
        const manifest = join(cwd, NxWorkspace.MANIFESTS[0]);
        const { license, repository } = yield* NxWorkspace.decodeFile(Metadata, NxWorkspace.MANIFESTS[0], { root });
        const emitted = Schema.decodeSync(Schema.fromJsonString(Schema.Json, { reviver: (_key, value: unknown) => (Predicate.isString(value) ? value.replace(/^\.\/(?<path>.+)(?<!\.d)\.(?:(?<module>[cm])ts|tsx?)$/v, `./${outDir}/$<path>.$<module>js`) : value) }));
        writeJsonFile(manifest, {
            ...Record.map(readJsonFile<Schema.JsonObject>(manifest), (value, key) => (outDir !== undefined && (key === 'exports' || key === 'imports') ? emitted(Formatter.formatJson(value)) : value)),
            ...(license !== undefined && { license }),
            ...(repository !== undefined && { repository: Predicate.isString(repository) ? repository : { ...repository, directory } }),
        });
        const staging = yield* fs.makeTempDirectoryScoped();
        const manager = detectPackageManager(root);
        const command = { npm: ['pack', '--pack-destination', staging], pnpm: ['pack', '--pack-destination', staging], bun: ['pm', 'pack', '--destination', staging], yarn: ['pack', '--out', join(staging, 'package.tgz')] }[manager];
        yield* run([manager, ...command, ...__unparsed__], { cwd, stdout: 'inherit', stderr: 'inherit' });
        const packed = yield* Effect.flatMap(fs.readDirectory(staging), ([name]) => Effect.fromNullishOr(name)).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${manager} ${command[0]} wrote no tarball of ${project.name}`)));
        yield* install([[join(staging, packed), resolve(root, outputPath)]]);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { pack };
