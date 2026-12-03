import { createRequire } from 'node:module';
import { join, relative, resolve } from 'node:path';
import { parseArgs } from 'node:util';
import { hashArray, normalizePath, type ProjectGraphProjectNode } from '@nx/devkit';
import { spawn } from '@rasm/nx/runtime';
import { Array, Cause, Effect, FileSystem, Option, Predicate, Schema, String, Struct } from 'effect';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';

// --- [MODELS] --------------------------------------------------------------------------

const Index = Schema.fromJsonString(Schema.Struct({ reply: Schema.Struct({ 'client-nx-cmake': Schema.optionalKey(Schema.Struct(Struct.Record(['codemodel-v2', 'cmakeFiles-v1', 'toolchains-v1', 'cache-v2'], Schema.Struct({ jsonFile: Schema.String })))) }) }));
const Codemodel = Schema.fromJsonString(
    Schema.Struct({
        paths: Schema.Struct({ source: Schema.String, build: Schema.String }),
        configurations: Schema.NonEmptyArray(
            Schema.Struct({
                directories: Schema.Array(Schema.Struct({ source: Schema.String, build: Schema.String, hasInstallRule: Schema.optionalKey(Schema.Boolean) })),
                projects: Schema.Array(Schema.Struct({ name: Schema.String, directoryIndexes: Schema.Array(Schema.Int) })),
                ...Struct.Record(['targets', 'abstractTargets'], Schema.Array(Schema.Struct({ jsonFile: Schema.String, projectIndex: Schema.Int }))),
            }),
        ),
    }),
);
const BacktraceGraph = Schema.Struct({ nodes: Schema.Array(Schema.Struct({ file: Schema.Int, command: Schema.optionalKey(Schema.Int), parent: Schema.optionalKey(Schema.Int) })), files: Schema.Array(Schema.String) });
const Target = Schema.fromJsonString(
    Schema.Struct({
        id: Schema.String,
        name: Schema.String,
        ...Struct.Record(['abstract', 'imported'], Schema.optionalKey(Schema.Boolean)),
        backtrace: Schema.optionalKey(Schema.Int),
        backtraceGraph: BacktraceGraph,
        artifacts: Schema.Struct({ path: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
        compileGroups: Schema.Struct({ language: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
        ...Struct.Record(
            ['linkLibraries', 'interfaceLinkLibraries', 'compileDependencies', 'interfaceCompileDependencies', 'objectDependencies', 'orderDependencies', 'dependencies'],
            Schema.Struct({ id: Schema.optionalKey(Schema.String), backtrace: Schema.optionalKey(Schema.Int) }).pipe(Schema.Array, Schema.optionalKey),
        ),
        ...Struct.Record(['sources', 'interfaceSources'], Schema.Struct({ path: Schema.String, isGenerated: Schema.optionalKey(Schema.Boolean) }).pipe(Schema.Array, Schema.optionalKey)),
    }),
);
const CMakeFiles = Schema.fromJsonString(
    Schema.Struct({
        inputs: Schema.Array(Schema.Struct({ path: Schema.String, ...Struct.Record(['isGenerated', 'isCMake'], Schema.optionalKey(Schema.Boolean)) })),
        globsDependent: Schema.Struct({ expression: Schema.String, recurse: Schema.optionalKey(Schema.Boolean), relative: Schema.optionalKey(Schema.String), paths: Schema.Array(Schema.String) }).pipe(Schema.Array, Schema.optionalKey),
    }),
);
const Toolchains = Schema.fromJsonString(Schema.Struct({ toolchains: Schema.Array(Schema.Struct({ language: Schema.String })) }));
const Cache = Schema.fromJsonString(Schema.Struct({ entries: Schema.Array(Schema.Struct({ name: Schema.String, value: Schema.String })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode =
    <S extends Schema.Decoder<unknown>>(schema: S, subject: string) =>
    (text: string) =>
        Effect.mapError(Schema.decodeEffect(schema)(text), (cause) => new Cause.UnknownError(cause, `${subject} holds no JSON in the form @rasm/nx-cmake reads`));

const locateRecord = (workspaceRoot: string, tree: string, preset: string) => join(workspaceDataDirectoryForWorkspace(workspaceRoot), 'cmake', hashArray([tree, preset]));

const findReply = Effect.fnUntraced(
    function* (workspaceRoot: string, tree: string, preset: string) {
        const fs = yield* FileSystem.FileSystem;
        const folder = yield* fs.readFileString(locateRecord(workspaceRoot, tree, preset));
        const reply = join(folder, '.cmake/api/v1/reply');
        const names = (yield* fs.readDirectory(reply)).toSorted();
        const newest = (kind: string) => names.findLast(String.startsWith(`${kind}-`))?.slice(kind.length);
        const stamp = yield* Effect.fromNullishOr(newest('index'));
        const error = newest('error') ?? stamp;
        return { folder, reply, index: `index${stamp}`, failed: error > stamp ? join(reply, `error${error}`) : undefined };
    },
    Effect.catchReason('PlatformError', 'NotFound', (_, cause) => new Cause.NoSuchElementError(cause.message)),
);

const readReply = Effect.fnUntraced(function* (workspaceRoot: string, tree: string, preset: string) {
    const { folder, reply, index, failed } = yield* findReply(workspaceRoot, tree, preset);
    const fs = yield* FileSystem.FileSystem;
    const read = <S extends Schema.Decoder<unknown>>(schema: S, { jsonFile }: { readonly jsonFile: string }) => Effect.flatMap(fs.readFileString(join(reply, jsonFile)), decode(schema, join(reply, jsonFile)));
    const { reply: replies } = yield* read(Index, { jsonFile: index });
    const kinds = yield* Effect.fromNullishOr(replies['client-nx-cmake']);
    const [{ paths, configurations }, files, { toolchains }, { entries }] = yield* Effect.all([read(Codemodel, kinds['codemodel-v2']), read(CMakeFiles, kinds['cmakeFiles-v1']), read(Toolchains, kinds['toolchains-v1']), read(Cache, kinds['cache-v2'])], { concurrency: 'unbounded' });
    const locate = (base: string) => (at: string) => normalizePath(relative(workspaceRoot, resolve(base, at))) || '.';
    const [source, built] = [locate(paths.source), locate(paths.build)];
    const directories = configurations[0].directories.map((directory) => ({ root: source(directory.source), directory: built(directory.build), install: directory.hasInstallRule === true }));
    const projects = configurations[0].projects.flatMap(({ name, directoryIndexes }) => {
        const held = directoryIndexes.flatMap((at) => Array.fromNullishOr(directories[at]));
        return Array.take(held, 1).map((top) => ({ ...top, name, directories: held }));
    });
    const targets = yield* Effect.forEach(
        configurations.flatMap((configuration) => [...configuration.targets, ...configuration.abstractTargets]),
        (listed) => Effect.zipWith(read(Target, listed), Effect.fromNullishOr(projects[listed.projectIndex]), (target, { root }) => ({ ...target, root })),
        { concurrency: 'unbounded' },
    );
    const variable = (name: string) => Option.fromUndefinedOr(entries.find((entry) => entry.name === name && entry.value.length > 0)?.value);
    const tidy = toolchains.flatMap(({ language }) => {
        const name = `CMAKE_${language}_CLANG_TIDY`;
        return Option.toArray(variable(name)).map((launcher) => {
            const { values } = parseArgs({ args: launcher.replaceAll(/(?<=^|;)-(?!-)/gu, '--').split(';'), options: { 'config-file': { type: 'string' }, 'format-style': { type: 'string' } }, strict: false, allowPositionals: true });
            return { language, variable: name, launcher, config: [values['config-file']].find(Predicate.isString), style: [values['format-style']].find(Predicate.isString) };
        });
    });
    return { folder, failed, source, built, projects, targets: targets.filter(({ imported, backtrace = -1, backtraceGraph }) => imported !== true && backtraceGraph.nodes[backtrace]?.command !== undefined), files, variable, tidy };
});

const require = createRequire(import.meta.url);

const configure = Effect.fnUntraced(function* ({ root, project }: { readonly root: string; readonly project: ProjectGraphProjectNode }, tree: string, preset: string, words: readonly string[]) {
    yield* spawn(['cmake', '--preset', preset, '-C', require.resolve('#/executors/configure/file-api.cmake'), ...words], { cwd: join(root, tree), env: { NX_CMAKE_RECORD: locateRecord(root, tree, preset) }, stdout: 'inherit', stderr: 'inherit' });
    const { folder, targets, tidy } = yield* readReply(root, tree, preset);
    const built = Array.dedupe(targets.filter((target) => target.root === project.data.root && target.abstract !== true).map(Struct.get('name')));
    return { folder, tidy, targets: Effect.fromOption(Option.liftPredicate(built, Array.isArrayNonEmpty), () => new Cause.NoSuchElementError(`${folder} holds no target of ${project.data.root}, as its configure adds none`)) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { BacktraceGraph, configure, decode, findReply, readReply };
