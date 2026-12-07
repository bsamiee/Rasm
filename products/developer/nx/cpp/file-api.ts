import { createRequire } from 'node:module';
import * as NodeOs from 'node:os';
import { basename, delimiter, dirname, isAbsolute, join, posix, resolve } from 'node:path';
import { env } from 'node:process';
import { parseArgs } from 'node:util';
import { hashArray, type ProjectGraphProjectNode } from '@nx/devkit';
import { paths } from '@rasm/nx/paths';
import { run } from '@rasm/process/run';
import { Array, Cause, Effect, FileSystem, Match, Option, type PlatformError, Predicate, Record, Schema, String, Struct } from 'effect';
import type { ChildProcess, CommandLine } from 'effect/process';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';

// --- [TYPES] ---------------------------------------------------------------------------

interface PresetFile {
    readonly file: string;
    readonly text: string;
    readonly presets: PresetsData;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CLIENT = 'client-nx-cpp';
const MACRO = /\$(?<namespace>penv)?\{(?<name>\w+)\}/gu;
const ENV_REF = /\$(?<kind>p?env)\{(?<name>\w+)\}/gu;
const USER_PRESETS = 'CMakeUserPresets.json';

// --- [MODELS] --------------------------------------------------------------------------

const Preset = Schema.StructWithRest(
    Schema.Struct({
        name: Schema.String,
        configurePreset: Schema.optionalKey(Schema.String),
        inherits: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.String)])),
        environment: Schema.optionalKey(Schema.Record(Schema.String, Schema.NullOr(Schema.String))),
        condition: Schema.optionalKey(Schema.Unknown),
    }),
    [Schema.Record(Schema.String, Schema.Unknown)],
);

class PresetsData extends Schema.Opaque<PresetsData>()(
    Schema.Struct({
        include: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        ...Struct.Record(['configurePresets', 'buildPresets', 'testPresets', 'packagePresets'], Preset.pipe(Schema.Array, Schema.optionalKey)),
        workflowPresets: Schema.Struct({ name: Schema.String, steps: Schema.NonEmptyArray(Schema.Struct({ type: Schema.Literals(['configure', 'build', 'test', 'package']), name: Schema.String })) }).pipe(Schema.Array, Schema.optionalKey),
    }),
) {}

const Presets = Schema.fromJsonString(PresetsData);

const RecordFile = Schema.fromJsonString(Schema.Struct({ preset: Schema.String, folder: Schema.String, index: Schema.optionalKey(Schema.String), failed: Schema.optionalKey(Schema.String) }));

const Index = Schema.fromJsonString(Schema.Struct({ reply: Schema.Struct({ [CLIENT]: Schema.optionalKey(Schema.Struct(Struct.Record(['codemodel-v2', 'cmakeFiles-v1', 'toolchains-v1', 'cache-v2'], Schema.Struct({ jsonFile: Schema.String })))) }) }));

const Codemodel = Schema.fromJsonString(
    Schema.Struct({
        paths: Schema.Struct({ source: Schema.String, build: Schema.String }),
        configurations: Schema.NonEmptyArray(
            Schema.Struct({
                directories: Schema.Array(Schema.Struct({ source: Schema.String, build: Schema.String, hasInstallRule: Schema.optionalKey(Schema.Boolean) })),
                projects: Schema.Array(Schema.Struct({ name: Schema.String, directoryIndexes: Schema.Array(Schema.Int) })),
                targets: Schema.Array(Schema.Struct({ jsonFile: Schema.String, projectIndex: Schema.Int })),
                abstractTargets: Schema.Array(Schema.Struct({ jsonFile: Schema.String, projectIndex: Schema.Int })).pipe(Schema.optionalKey),
            }),
        ),
    }),
);

class BacktraceGraph extends Schema.Opaque<BacktraceGraph>()(
    Schema.Struct({
        nodes: Schema.Array(Schema.Struct({ file: Schema.Int, command: Schema.optionalKey(Schema.Int), parent: Schema.optionalKey(Schema.Int) })),
        files: Schema.Array(Schema.String),
    }),
) {}

const Target = Schema.fromJsonString(
    Schema.Struct({
        id: Schema.String,
        name: Schema.String,
        ...Struct.Record(['abstract', 'imported'], Schema.optionalKey(Schema.Boolean)),
        backtrace: Schema.optionalKey(Schema.Int),
        backtraceGraph: BacktraceGraph,
        paths: Schema.optionalKey(Schema.Struct({ build: Schema.String, source: Schema.String })),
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

// --- [SERVICES] ------------------------------------------------------------------------

const require = createRequire(import.meta.url);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode =
    <S extends Schema.Decoder<unknown>>(schema: S, subject: string) =>
    (text: string) =>
        Effect.mapError(Schema.decodeEffect(schema)(text), (cause) => new Cause.UnknownError(cause, `${subject} does not decode`));

const findListFile = ({ nodes, files }: BacktraceGraph, at: number | undefined) => {
    const frames = Array.unfold(at, (index) => Option.map(Option.fromUndefinedOr(nodes[index ?? -1]), ({ file, parent }) => [file, parent] as const));
    return frames.slice(-1).flatMap((file) => Array.fromNullishOr(files[file]));
};

const collectStrings = (value: unknown): readonly string[] =>
    Match.value(value).pipe(
        Match.when(Predicate.isString, (text) => [text]),
        Match.when(globalThis.Array.isArray, (items) => items.flatMap(collectStrings)),
        Match.when(Predicate.isObject, (record) => Record.values(record).flatMap(collectStrings)),
        Match.orElse(() => Array.empty<string>()),
    );

const recordDir = (workspaceRoot: string, tree: string) => join(workspaceDataDirectoryForWorkspace(workspaceRoot), 'cpp', hashArray([tree]));

const locateRecord = (workspaceRoot: string, tree: string, preset: string, variables: readonly string[]) =>
    join(
        recordDir(workspaceRoot, tree),
        `${hashArray([
            tree,
            preset,
            ...Array.dedupe(variables)
                .toSorted()
                .map((name) => `${name}=${env[name] ?? ''}`),
        ])}.json`,
    );

const includePresets = (workspaceRoot: string, tree: string, file: string, seen: ReadonlySet<string> = new Set()): Effect.Effect<readonly PresetFile[], PlatformError.PlatformError | Cause.UnknownError, FileSystem.FileSystem> =>
    seen.has(file)
        ? Effect.succeed([])
        : Effect.gen(function* () {
              const nextSeen = new Set(seen).add(file);
              const text = yield* FileSystem.FileSystem.use((fs) => fs.readFileString(join(workspaceRoot, file)));
              const presets = yield* decode(Presets, file)(text);
              const [source, folder] = [join(workspaceRoot, tree), join(workspaceRoot, posix.dirname(file))];
              const macros: Record.ReadonlyRecord<string, string> = { sourceDir: source, sourceParentDir: dirname(source), sourceDirName: basename(source), fileDir: folder, hostSystemName: NodeOs.type().replace(/^Windows_NT$/u, 'Windows'), pathListSep: delimiter, dollar: '$' };
              const named = (presets.include ?? []).map((at) => at.replaceAll(MACRO, (macro, penv: string | undefined, name: string) => (penv === undefined ? (macros[name] ?? macro) : (env[name] ?? ''))));
              const nested = yield* Effect.forEach(named, (at) => includePresets(workspaceRoot, tree, paths.relativize(workspaceRoot, resolve(folder, at)), nextSeen));
              return [{ file, text, presets }, ...nested.flat()];
          });

const readPresets = Effect.fnUntraced(function* (workspaceRoot: string, tree: string, file: string) {
    const user = posix.join(tree, USER_PRESETS);
    const project = yield* includePresets(workspaceRoot, tree, file);
    const local = yield* includePresets(workspaceRoot, tree, user).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed([])));
    const read = Array.dedupeWith([...project, ...local], (left, right) => left.file === right.file);
    const tracked = project.map(Struct.get('file'));
    const files = read.map(Struct.get('file'));
    const declared = read.flatMap(({ presets }) => presets.configurePresets ?? []);
    const byName = Record.fromIterableWith(declared, (preset) => [preset.name, preset] as const);
    const parents = Record.fromIterableWith(declared, ({ name, inherits = [] }) => [name, Array.ensure(inherits)] as const);
    const lineage = (name: string, visited: ReadonlySet<string> = new Set()): readonly string[] => (visited.has(name) ? [] : Array.dedupe([name, ...(parents[name] ?? []).flatMap((parent) => lineage(parent, new Set(visited).add(name)))]));
    const includeEntries = read.flatMap(({ presets }) => presets.include ?? []);
    const includeVariables = Array.dedupe(includeEntries.flatMap((entry) => [...entry.matchAll(ENV_REF)]).flatMap(({ groups }) => (groups?.['kind'] === 'penv' && groups['name'] !== undefined ? [groups['name']] : [])));
    const presetVariables = (name: string): readonly string[] => {
        const chain = lineage(name).flatMap((each) => Array.fromNullishOr(byName[each]));
        const ownEnv = new Set(chain.flatMap((preset) => Record.keys(preset.environment ?? {})));
        const refs = chain.flatMap((preset) => collectStrings(preset).flatMap((text) => [...text.matchAll(ENV_REF)]));
        return Array.dedupe([...includeVariables, ...refs.flatMap(({ groups }) => (groups?.['name'] !== undefined && (groups['kind'] === 'penv' || !ownEnv.has(groups['name'])) ? [groups['name']] : []))]).toSorted();
    };
    const allVariables = Array.dedupe(read.flatMap(({ text }) => [...text.matchAll(ENV_REF)].flatMap(({ groups }) => Array.fromNullishOr(groups?.['name']))));
    return { read, files, tracked, user, declared, byName, lineage, presetVariables, allVariables };
});

const findReply = Effect.fnUntraced(
    function* (workspaceRoot: string, tree: string, preset: string, variables: readonly string[]) {
        const fs = yield* FileSystem.FileSystem;
        const record = locateRecord(workspaceRoot, tree, preset, variables);
        const { folder } = yield* fs.readFileString(record).pipe(Effect.flatMap(decode(RecordFile, record)));
        const reply = join(folder, '.cmake/api/v1/reply');
        const names = (yield* fs.readDirectory(reply)).toSorted();
        const newest = (kind: string) => names.findLast(String.startsWith(`${kind}-`))?.slice(kind.length);
        const stamp = yield* Effect.fromNullishOr(newest('index'));
        const error = newest('error') ?? stamp;
        return { record, folder, reply, index: `index${stamp}`, failed: error > stamp ? join(reply, `error${error}`) : undefined };
    },
    Effect.catchReason('PlatformError', 'NotFound', (_, cause) => new Cause.NoSuchElementError(cause.message)),
);

const stampRecord = (workspaceRoot: string, tree: string, preset: string, variables: readonly string[]) =>
    findReply(workspaceRoot, tree, preset, variables).pipe(
        Effect.flatMap(({ record, folder, index, failed }) =>
            Schema.encodeEffect(RecordFile)({ preset, folder, index, ...(failed !== undefined && { failed }) }).pipe(
                Effect.orDie,
                Effect.flatMap((encoded) => FileSystem.FileSystem.use((fs) => fs.writeFileString(record, encoded))),
            ),
        ),
        Effect.catchIf(Cause.isNoSuchElementError, () => Effect.void),
    );

const pruneRecords = Effect.fnUntraced(function* (workspaceRoot: string, tree: string, declared: ReadonlySet<string>) {
    const fs = yield* FileSystem.FileSystem;
    const dir = recordDir(workspaceRoot, tree);
    const entries = yield* fs.readDirectory(dir).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
    yield* Effect.forEach(
        entries,
        Effect.fnUntraced(function* (entry) {
            const at = join(dir, entry);
            const keep = yield* fs.readFileString(at).pipe(
                Effect.flatMap(decode(RecordFile, at)),
                Effect.map(({ preset }) => declared.has(preset)),
                Effect.orElseSucceed(() => false),
            );
            yield* keep ? Effect.void : fs.remove(at, { force: true });
        }),
        { concurrency: 'unbounded', discard: true },
    );
});

const readReply = Effect.fnUntraced(function* (workspaceRoot: string, tree: string, preset: string, variables: readonly string[]) {
    const { record, folder, reply, index, failed } = yield* findReply(workspaceRoot, tree, preset, variables);
    const fs = yield* FileSystem.FileSystem;
    const read = <S extends Schema.Decoder<unknown>>(schema: S, { jsonFile }: { readonly jsonFile: string }) => Effect.flatMap(fs.readFileString(join(reply, jsonFile)), decode(schema, join(reply, jsonFile)));
    const { reply: replies } = yield* read(Index, { jsonFile: index });
    const kinds = yield* Effect.fromNullishOr(replies[CLIENT]);
    const [{ paths: modelPaths, configurations }, files, { toolchains }, { entries }] = yield* Effect.all([read(Codemodel, kinds['codemodel-v2']), read(CMakeFiles, kinds['cmakeFiles-v1']), read(Toolchains, kinds['toolchains-v1']), read(Cache, kinds['cache-v2'])], { concurrency: 'unbounded' });
    const locate = (base: string) => (at: string) => paths.relativize(workspaceRoot, resolve(base, at));
    const [source, built] = [locate(modelPaths.source), locate(modelPaths.build)];
    const directories = configurations[0].directories.map((directory) => ({ root: source(directory.source), directory: built(directory.build), install: directory.hasInstallRule === true }));
    const projects = configurations[0].projects.flatMap(({ name, directoryIndexes }) => {
        const held = directoryIndexes.flatMap((at) => Array.fromNullishOr(directories[at]));
        return Array.take(held, 1).map((top) => ({ ...top, name, directories: held }));
    });
    const allTargets = yield* Effect.forEach(
        configurations.flatMap((configuration) => [...configuration.targets, ...(configuration.abstractTargets ?? [])]),
        (listed) => Effect.zipWith(read(Target, listed), Effect.fromNullishOr(projects[listed.projectIndex]), (target, { root }) => ({ ...target, root })),
        { concurrency: 'unbounded' },
    );
    const targets = allTargets.filter(({ imported, backtrace = -1, backtraceGraph }) => imported !== true && backtraceGraph.nodes[backtrace]?.command !== undefined);
    const importedTargets = allTargets.filter(({ imported }) => imported === true);
    const variable = (name: string) => Option.fromUndefinedOr(entries.find((entry) => entry.name === name && entry.value.length > 0)?.value);
    const tidy = toolchains.flatMap(({ language }) => {
        const name = `CMAKE_${language}_CLANG_TIDY`;
        const fixesDir = Option.getOrUndefined(variable(`${name}_EXPORT_FIXES_DIR`));
        return Option.toArray(variable(name)).map((launcher) => {
            const { values } = parseArgs({ args: launcher.replaceAll(/(?<=^|;)-(?!-)/gu, '--').split(';'), options: { 'config-file': { type: 'string' } }, strict: false, allowPositionals: true });
            const config = values['config-file'];
            return { language, variable: name, launcher, config: Predicate.isString(config) ? config : undefined, fixesDir };
        });
    });
    return { record, folder, reply, index, failed, source, built, projects, targets, importedTargets, files, variable, tidy };
});

const runCommand = (argv: readonly [program: string, ...args: readonly CommandLine.Word[]], options?: ChildProcess.CommandOptions) => Effect.map(run(argv, options), Struct.get('stdout'));

const configure = Effect.fnUntraced(function* ({ root, project }: { readonly root: string; readonly project: ProjectGraphProjectNode }, tree: string, preset: string, words: readonly string[]) {
    const { presetVariables } = yield* readPresets(root, tree, posix.join(tree, 'CMakePresets.json'));
    const variables = presetVariables(preset);
    const record = locateRecord(root, tree, preset, variables);
    yield* runCommand(['cmake', '--preset', preset, '-C', require.resolve('#/executors/cmake/file-api.cmake'), ...words], {
        cwd: join(root, tree),
        env: { NX_CPP_RECORD: record, NX_CPP_PRESET: preset },
        stdout: 'inherit',
        stderr: 'inherit',
    }).pipe(Effect.ensuring(stampRecord(root, tree, preset, variables).pipe(Effect.ignore)));
    const { folder, projects, targets, tidy } = yield* readReply(root, tree, preset, variables);
    const own = targets.filter((target) => target.root === project.data.root && target.abstract !== true);
    const built = Array.dedupe(own.map(Struct.get('name')));
    const languages = new Set(own.flatMap(({ compileGroups = [] }) => compileGroups.map(Struct.get('language'))));
    const memberDirectories = Array.dedupe([...own.flatMap(({ paths: targetPaths }) => Array.fromNullishOr(targetPaths?.build)).map((at) => resolve(folder, at)), ...projects.filter((each) => each.root === project.data.root).map(({ directory }) => resolve(root, directory))]);
    const fixesDirs = Array.dedupe(tidy.filter(({ fixesDir, language }) => fixesDir !== undefined && (languages.size === 0 || languages.has(language))).flatMap(({ fixesDir = '' }) => (isAbsolute(fixesDir) ? [fixesDir] : memberDirectories.map((dir) => resolve(dir, fixesDir)))));
    return {
        folder,
        tidy,
        fixesDirs,
        targets: Effect.fromOption(Option.liftPredicate(built, Array.isArrayNonEmpty), () => new Cause.NoSuchElementError(`${folder}: configure adds no target of ${project.data.root}`)),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const fileApi = Object.assign(readReply, { BacktraceGraph, configure, decode, findListFile, locateRecord, pruneRecords, readPresets, run: runCommand });

// --- [EXPORTS] -------------------------------------------------------------------------

export { fileApi };
