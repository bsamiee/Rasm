import { lstatSync } from 'node:fs';
import { cp } from 'node:fs/promises';
import { basename, join, posix, relative, resolve } from 'node:path';
import { detectPackageManager, normalizePath, readJsonFile, writeJsonFile } from '@nx/devkit';
import { install } from '@rasm/nx/delivery/install';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Boolean, Cause, Effect, FileSystem, Match, PathFilter, Predicate, Record, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const MODULE_EXTENSION = /\.(?:(?<format>[cm])ts|tsx?)$/v;
const MODULES_AT = new Set(['exports', 'imports', 'sideEffects', 'bin', 'main', 'module']);

// --- [TYPES] ---------------------------------------------------------------------------

const Metadata = Schema.fromJsonString(Schema.Struct({ license: Schema.optionalKey(Schema.String), repository: Schema.optionalKey(Schema.Union([Schema.String, Schema.JsonObject])) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const rewrite: (value: Schema.Json, outDir: string) => Schema.Json = Match.fn((...[value]: Parameters<typeof rewrite>) => value).pipe(
    Match.when(Predicate.isString, (file, _, outDir) => {
        const target = file.replace(MODULE_EXTENSION, '.$<format>js');
        const declaration = file.endsWith('.ts') ? posix.basename(file).includes('.d.') : /\.d\.[cm]ts$/v.test(file);
        return target !== file && file.startsWith('./') && !declaration ? `./${posix.join(outDir, target)}` : file;
    }),
    Match.when(Array.isArray<Schema.Json>, (items, _, outDir) => items.map((item) => rewrite(item, outDir))),
    Match.when(
        (node: Schema.Json): node is Schema.JsonObject => Predicate.isObject(node),
        (entries, _, outDir) => Record.map(entries, (item) => rewrite(item, outDir)),
    ),
    Match.orElse((value) => value),
);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const packExecutor = executor(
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
        const workspace = join(root, NxWorkspace.MANIFESTS[1]);
        const modules = join(source, 'node_modules');
        const [licenses, { license, repository }] = yield* Effect.all(
            [
                fs.glob('[Ll][Ii][Cc][Ee][Nn][CScs][Ee]*', { root }),
                NxWorkspace.decodeFile(Metadata, NxWorkspace.MANIFESTS[0], { root }),
                Effect.tryPromise({
                    try: () => cp(source, cwd, { recursive: true, verbatimSymlinks: true, filter: (path) => path === source || (basename(path) !== 'node_modules' && basename(path) !== '.git' && (!PathFilter.excludes(selection, normalizePath(relative(source, path))) || lstatSync(path).isDirectory())) }),
                    catch: (cause) => new Cause.UnknownError(cause, `Failed to stage ${project.name}`),
                }),
            ],
            { concurrency: 'unbounded' },
        );
        yield* Effect.all(
            [
                fs.symlink(workspace, join(cwd, NxWorkspace.MANIFESTS[1])).pipe(Effect.when(Effect.all([fs.exists(workspace), fs.exists(join(cwd, NxWorkspace.MANIFESTS[1]))]).pipe(Effect.map(([hasWorkspace, hasStagedWorkspace]) => hasWorkspace && !hasStagedWorkspace)))),
                fs.symlink(modules, join(cwd, 'node_modules')).pipe(Effect.when(fs.exists(modules))),
                Effect.forEach(licenses, (file) => fs.copyFile(join(root, file), join(cwd, file)).pipe(Effect.when(Effect.map(fs.exists(join(cwd, file)), Boolean.not))), { concurrency: 'unbounded', discard: true }),
            ],
            { concurrency: 'unbounded', discard: true },
        );
        const manifest = join(cwd, NxWorkspace.MANIFESTS[0]);
        const own = readJsonFile<Schema.JsonObject>(manifest);
        writeJsonFile(manifest, {
            ...(license !== undefined && { license }),
            ...(repository !== undefined && { repository: Predicate.isString(repository) ? repository : { ...repository, directory } }),
            ...Record.map(own, (value, key) => {
                const mappedValue = outDir !== undefined && MODULES_AT.has(key) ? rewrite(value, outDir) : value;
                return key === 'sideEffects' && Array.isArray(mappedValue) ? Array.dedupe(mappedValue) : mappedValue;
            }),
        });
        const staging = yield* fs.makeTempDirectoryScoped();
        const manager = detectPackageManager(root);
        const command = { npm: ['pack', '--pack-destination', staging], pnpm: ['pack', '--pack-destination', staging], bun: ['pm', 'pack', '--destination', staging], yarn: ['pack', '--out', join(staging, 'package.tgz')] }[manager];
        yield* runProcess([manager, ...command, ...__unparsed__], { cwd, stdout: 'inherit', stderr: 'inherit' });
        const tarball = yield* Effect.flatMap(fs.readDirectory(staging), ([name]) => Effect.fromNullishOr(name)).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${manager} ${command[0]} wrote no tarball of ${project.name}`)));
        yield* install([[join(staging, tarball), resolve(root, outputPath)]]);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { packExecutor };
