import { join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import { hashArray, normalizePath, type ProjectGraphProjectNode } from '@nx/devkit';
import { spawned } from '@rasm/nx/runtime';
import { Array, Cause, Effect, FileSystem, Option, Order, Predicate, Schema, String, Struct } from 'effect';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';

// --- [MODELS] --------------------------------------------------------------------------

const Recorded = Schema.fromJsonString(Schema.Struct({ folder: Schema.String }));
const Replied = Schema.Struct({ jsonFile: Schema.String });
const Index = Schema.fromJsonString(Schema.Struct({ reply: Schema.Struct({ 'client-nx-cmake': Schema.optionalKey(Schema.Struct({ 'codemodel-v2': Replied, 'cmakeFiles-v1': Replied, 'toolchains-v1': Replied, 'cache-v2': Replied })) }) }));
const Listed = Schema.Struct({ jsonFile: Schema.String, projectIndex: Schema.Int });
const Codemodel = Schema.fromJsonString(
    Schema.Struct({
        paths: Schema.Struct({ source: Schema.String, build: Schema.String }),
        configurations: Schema.NonEmptyArray(
            Schema.Struct({
                directories: Schema.Array(Schema.Struct({ source: Schema.String, build: Schema.String, hasInstallRule: Schema.optionalKey(Schema.Boolean) })),
                projects: Schema.Array(Schema.Struct({ name: Schema.String, directoryIndexes: Schema.Array(Schema.Int) })),
                targets: Schema.Array(Listed),
                abstractTargets: Schema.Array(Listed),
            }),
        ),
    }),
);
const Backtraced = Schema.Struct({ nodes: Schema.Array(Schema.Struct({ file: Schema.Int, command: Schema.optionalKey(Schema.Int), parent: Schema.optionalKey(Schema.Int) })), files: Schema.Array(Schema.String) });
const Referenced = Schema.Struct({ id: Schema.optionalKey(Schema.String), backtrace: Schema.optionalKey(Schema.Int) }).pipe(Schema.Array, Schema.optionalKey);
const Sourced = Schema.Struct({ path: Schema.String, isGenerated: Schema.optionalKey(Schema.Boolean) }).pipe(Schema.Array, Schema.optionalKey);
const Target = Schema.fromJsonString(
    Schema.Struct({
        id: Schema.String,
        name: Schema.String,
        abstract: Schema.optionalKey(Schema.Boolean),
        imported: Schema.optionalKey(Schema.Boolean),
        isGeneratorProvided: Schema.optionalKey(Schema.Boolean),
        backtrace: Schema.optionalKey(Schema.Int),
        backtraceGraph: Backtraced,
        artifacts: Schema.Struct({ path: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
        compileGroups: Schema.Struct({ language: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
        linkLibraries: Referenced,
        interfaceLinkLibraries: Referenced,
        compileDependencies: Referenced,
        interfaceCompileDependencies: Referenced,
        dependencies: Referenced,
        sources: Sourced,
        interfaceSources: Sourced,
    }),
);
const Inputs = Schema.fromJsonString(
    Schema.Struct({
        inputs: Schema.Array(Schema.Struct({ path: Schema.String, isGenerated: Schema.optionalKey(Schema.Boolean), isCMake: Schema.optionalKey(Schema.Boolean) })),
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

const load = <S extends Schema.Decoder<unknown>>(schema: S, file: string) => FileSystem.FileSystem.use((fs) => fs.readFileString(file)).pipe(Effect.flatMap(decode(schema, file)));

const record = (workspaceRoot: string, tree: string, preset: string) => join(workspaceDataDirectoryForWorkspace(workspaceRoot), 'cmake', `${hashArray([tree, preset])}.json`);

const findReply = Effect.fnUntraced(
    function* (workspaceRoot: string, tree: string, preset: string) {
        const { folder } = yield* load(Recorded, record(workspaceRoot, tree, preset));
        const reply = resolve(workspaceRoot, folder, '.cmake/api/v1/reply');
        const names = yield* FileSystem.FileSystem.use((fs) => fs.readDirectory(reply));
        const newest = (prefix: string) => Option.map(Option.liftPredicate(names.filter(String.startsWith(prefix)).map(String.slice(prefix.length)), Array.isArrayNonEmpty), Array.max(Order.String));
        const stamp = yield* Effect.fromOption(newest('index-'));
        const failed = Option.filter(newest('error-'), (error) => error > stamp);
        return { folder: resolve(workspaceRoot, folder), reply, index: `index-${stamp}`, failed: Option.getOrUndefined(Option.map(failed, (error) => join(reply, `error-${error}`))) };
    },
    Effect.catchReason('PlatformError', 'NotFound', (_, cause) => new Cause.NoSuchElementError(cause.message)),
);

const readReply = Effect.fnUntraced(function* (workspaceRoot: string, tree: string, preset: string) {
    const { folder, reply, index, failed } = yield* findReply(workspaceRoot, tree, preset);
    const { reply: replies } = yield* load(Index, join(reply, index));
    const kinds = yield* Effect.fromNullishOr(replies['client-nx-cmake']);
    const [{ paths, configurations }, files, { toolchains }, { entries }] = yield* Effect.all(
        [load(Codemodel, join(reply, kinds['codemodel-v2'].jsonFile)), load(Inputs, join(reply, kinds['cmakeFiles-v1'].jsonFile)), load(Toolchains, join(reply, kinds['toolchains-v1'].jsonFile)), load(Cache, join(reply, kinds['cache-v2'].jsonFile))],
        { concurrency: 'unbounded' },
    );
    const locate = (base: string) => (at: string) => normalizePath(relative(workspaceRoot, resolve(base, at))) || '.';
    const [source, built] = [locate(paths.source), locate(paths.build)];
    const projects = configurations[0].projects.flatMap(({ name, directoryIndexes }) => {
        const directories = directoryIndexes.flatMap((at) => Array.fromNullishOr(configurations[0].directories[at])).map((held) => ({ root: source(held.source), directory: built(held.build), install: held.hasInstallRule === true }));
        return Array.take(directories, 1).map((top) => ({ ...top, name, directories }));
    });
    const listed = configurations.flatMap(({ targets, abstractTargets }) => [...targets, ...abstractTargets]);
    const targets = yield* Effect.forEach(
        listed,
        Effect.fnUntraced(function* ({ jsonFile, projectIndex }) {
            const [target, { root }] = yield* Effect.all([load(Target, join(reply, jsonFile)), Effect.fromNullishOr(projects[projectIndex])]);
            return { ...target, root };
        }),
        { concurrency: 'unbounded' },
    );
    const variables = new Map(entries.map(({ name, value }) => [name, value] as const));
    const variable = (name: string) => Option.filter(Option.fromUndefinedOr(variables.get(name)), String.isNonEmpty);
    const tidy = toolchains.flatMap(({ language }) => {
        const name = `CMAKE_${language}_CLANG_TIDY`;
        return Option.toArray(variable(name)).map((value) => {
            const { values } = parseArgs({ args: value.replaceAll(/(?<=^|;)-(?!-)/gu, '--').split(';'), options: { 'config-file': { type: 'string' }, 'format-style': { type: 'string' } }, strict: false, allowPositionals: true });
            return { language, variable: name, launcher: value.split(';'), config: [values['config-file']].find(Predicate.isString), style: [values['format-style']].find(Predicate.isString) };
        });
    });
    return {
        folder,
        failed,
        source,
        built,
        projects,
        targets: targets.filter(({ imported, isGeneratorProvided, backtrace, backtraceGraph }) => imported !== true && isGeneratorProvided !== true && (backtrace === undefined || backtraceGraph.nodes[backtrace]?.command !== undefined)),
        files,
        variable,
        tidy,
    };
});

const configure = Effect.fnUntraced(function* ({ root, project }: { readonly root: string; readonly project: ProjectGraphProjectNode }, tree: string, preset: string, words: readonly string[]) {
    yield* spawned(['cmake', '--preset', preset, '-C', fileURLToPath(import.meta.resolve('#/executors/configure/file-api.cmake')), ...words], { cwd: join(root, tree), env: { NX_CMAKE_RECORD: record(root, tree, preset) }, stdout: 'inherit', stderr: 'inherit' });
    const { folder, targets, tidy } = yield* readReply(root, tree, preset);
    const built = Array.dedupe(targets.filter((target) => target.root === project.data.root && target.abstract !== true).map(Struct.get('name')));
    return { folder, tidy, targets: Effect.fromOption(Option.liftPredicate(built, Array.isArrayNonEmpty), () => new Cause.NoSuchElementError(`${folder} holds no target of ${project.data.root}, as its configure adds none`)) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Backtraced, configure, decode, findReply, load, readReply };
