import { lstatSync } from 'node:fs';
import { cp } from 'node:fs/promises';
import { basename, join, relative, resolve } from 'node:path';
import { detectPackageManager, readJsonFile, writeJsonFile } from '@nx/devkit';
import { install } from '@rasm/nx/delivery/install';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Boolean, Cause, Effect, FileSystem, Formatter, PathFilter, Predicate, Record, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Metadata = Schema.fromJsonString(Schema.Struct({ license: Schema.optionalKey(Schema.String), repository: Schema.optionalKey(Schema.Union([Schema.String, Schema.JsonObject])) }));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const pack = executor(
    Schema.Struct({
        outputPath: Schema.NonEmptyString.annotate({ description: 'Workspace-relative tarball the finished archive replaces at once' }),
        outDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Package-relative directory of compiled modules' }),
        files: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Package files and metadata the package manager reads, relative to the package root' }),
    }).annotate({ description: 'Packs a workspace package into a tarball using the workspace package manager' }),
    function* ({ outputPath, outDir, files, __unparsed__ }, { root, project }) {
        const fs = yield* FileSystem.FileSystem;
        const directory = project.data.root;
        const source = resolve(root, directory);
        const cwd = yield* fs.makeTempDirectoryScoped();
        const selection = PathFilter.select(files ?? ['**'], { dot: true });
        yield* Effect.tryPromise({
            try: () => cp(source, cwd, { recursive: true, verbatimSymlinks: true, filter: (at) => basename(at) !== 'node_modules' && basename(at) !== '.git' && (lstatSync(at).isDirectory() || !PathFilter.excludes(selection, relative(source, at))) }),
            catch: (cause) => new Cause.UnknownError(cause, `Failed to stage ${project.name}`),
        });
        const workspace = join(root, NxWorkspace.MANIFESTS[1]);
        yield* fs.symlink(workspace, join(cwd, NxWorkspace.MANIFESTS[1])).pipe(Effect.when(fs.exists(workspace)));
        const licenses = yield* fs.glob('[Ll][Ii][Cc][Ee][Nn][CScs][Ee]*', { root });
        yield* Effect.forEach(licenses, (file) => fs.copyFile(join(root, file), join(cwd, file)).pipe(Effect.when(Effect.map(fs.exists(join(cwd, file)), Boolean.not))));
        const modules = join(source, 'node_modules');
        yield* fs.symlink(modules, join(cwd, 'node_modules')).pipe(Effect.when(fs.exists(modules)));
        const manifest = join(cwd, NxWorkspace.MANIFESTS[0]);
        const { license, repository } = yield* NxWorkspace.decodeFile(Metadata, NxWorkspace.MANIFESTS[0], { root });
        const emitted = Schema.decodeSync(Schema.fromJsonString(Schema.Json, { reviver: (_key, value: unknown) => (Predicate.isString(value) ? value.replace(/^\.\/(?<path>.+)(?<!\.d)\.(?:(?<module>[cm])ts|tsx?)$/v, `./${outDir}/$<path>.$<module>js`) : value) }));
        const own = readJsonFile<Schema.JsonObject>(manifest);
        const modulesAt = new Set(['exports', 'imports', 'sideEffects', 'bin', 'main', 'module']);
        writeJsonFile(manifest, {
            ...(license !== undefined && { license }),
            ...(repository !== undefined && { repository: Predicate.isString(repository) ? repository : { ...repository, directory } }),
            ...Record.map(own, (value, key) => {
                const mapped = outDir !== undefined && modulesAt.has(key) ? emitted(Formatter.formatJson(value)) : value;
                return key === 'sideEffects' && Array.isArray(mapped) ? Array.dedupe(mapped) : mapped;
            }),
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
