import { type } from 'node:os';
import { basename, delimiter, dirname, isAbsolute, join, posix, resolve } from 'node:path';
import { env, platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import { hashArray } from '@nx/devkit';
import { FileLock, globWithWorkspaceContext, hashFile, hashObject } from '@nx/devkit/internal';
import { CMakeLists } from '@rasm/nx/cmake-lists';
import type { NxError } from '@rasm/nx/errors';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Data, Effect, Exit, FileSystem, Function, identity, Match, Option, Order, type PlatformError, Predicate, Record, Result, Schema, SchemaTransformation, String, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Condition = (typeof leaves)[number]['Type'] | { readonly type: 'anyOf' | 'allOf'; readonly conditions: readonly Condition[] } | { readonly type: 'not'; readonly condition: Condition };

// --- [CONSTANTS] -----------------------------------------------------------------------

const CLIENT = 'client-nx-cpp';
const KINDS = ['codemodel-v2', 'cmakeFiles-v1', 'toolchains-v1', 'cache-v2'] as const;
const STEPS = ['configure', 'build', 'test', 'package'] as const;
const MACRO = /\$(?<namespace>penv)?\{(?<name>\w+)\}/gu;
const ENV_REF = /\$(?<kind>p?env)\{(?<name>\w+)\}/gu;
const GENERATED_ARTIFACTS = 'generated_artifacts';
const APP_RUNTIME = /\.app\/Contents\/+(?:Frameworks|MacOS)(?:[/;"]|$)/u;
const OVERLAYS = { 'overlay-ports': 'VCPKG_OVERLAY_PORTS', 'overlay-triplets': 'VCPKG_OVERLAY_TRIPLETS' } as const;
const HOST_SYSTEM = '${hostSystemName}';
const SYSTEMS: Record.ReadonlyRecord<string, typeof NxWorkspace.Platform.Type> = { Darwin: 'darwin', Linux: 'linux', Windows: 'win32' };
const BENCHMARK_TARGETS = new Set(['benchmark::benchmark', 'benchmark::benchmark_main']);
const GPU_PACKAGES = new Set(['Vulkan', 'CUDA', 'OpenCL', 'OpenGL']);
const GPU_LINK = /-framework\s+(?:Metal(?:FX)?|AppKit|UIKit)\b|\.app\/Contents\/(?:Frameworks|MacOS)\b/u;
const LAUNCHER_LANGUAGES = ['C', 'CXX', 'OBJC', 'OBJCXX'] as const;
const TOOLCHAIN_EXECUTABLES = ['cmake', 'ninja', 'clang', 'clang++'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Const = Schema.Struct({ type: Schema.Literal('const'), value: Schema.Boolean });
const comparison = { lhs: Schema.String, rhs: Schema.String };
const search = { string: Schema.String, list: Schema.Array(Schema.String) };
const pattern = { string: Schema.String, regex: Schema.String };
const leaves = [
    Schema.Union([Schema.Boolean, Const]).pipe(Schema.decodeTo(Const, SchemaTransformation.transform({ decode: (held) => (Predicate.isBoolean(held) ? Const.make({ type: 'const', value: held }) : held), encode: identity }))),
    Schema.Struct({ type: Schema.Literal('equals'), ...comparison }),
    Schema.Struct({ type: Schema.Literal('notEquals'), ...comparison }),
    Schema.Struct({ type: Schema.Literal('inList'), ...search }),
    Schema.Struct({ type: Schema.Literal('notInList'), ...search }),
    Schema.Struct({ type: Schema.Literal('matches'), ...pattern }),
    Schema.Struct({ type: Schema.Literal('notMatches'), ...pattern }),
] as const;
const Condition = Schema.Union([
    ...leaves,
    Schema.Struct({ type: Schema.Literal('anyOf'), conditions: Schema.Array(Schema.suspend((): Schema.Decoder<Condition> => Condition)) }),
    Schema.Struct({ type: Schema.Literal('allOf'), conditions: Schema.Array(Schema.suspend((): Schema.Decoder<Condition> => Condition)) }),
    Schema.Struct({ type: Schema.Literal('not'), condition: Schema.suspend((): Schema.Decoder<Condition> => Condition) }),
]).pipe(Schema.toTaggedUnion('type'));

class Preset extends Schema.Opaque<Preset>()(
    Schema.StructWithRest(
        Schema.Struct({
            name: Schema.String,
            configurePreset: Schema.optionalKey(Schema.String),
            inherits: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.String)])),
            environment: Schema.optionalKey(Schema.Record(Schema.String, Schema.NullOr(Schema.String))),
            inheritConfigureEnvironment: Schema.optionalKey(Schema.Boolean),
            condition: Condition.pipe(Schema.NullOr, Schema.optionalKey),
        }),
        [Schema.Record(Schema.String, Schema.Unknown)],
    ),
) {}

class Presets extends Schema.Opaque<Presets>()(
    Schema.Struct({
        include: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        ...Struct.Record(['configurePresets', 'buildPresets', 'testPresets', 'packagePresets'], Preset.pipe(Schema.Array, Schema.optionalKey)),
        workflowPresets: Schema.Struct({ name: Schema.String, steps: Schema.NonEmptyArray(Schema.Struct({ type: Schema.Literals(STEPS), name: Schema.String })) }).pipe(Schema.Array, Schema.optionalKey),
    }).pipe(Schema.fromJsonString),
) {}

const RecordFile = Schema.fromJsonString(Schema.Struct({ preset: Schema.String, folder: Schema.String, ...Struct.Record(['index', 'failed', 'stamp'], Schema.optionalKey(Schema.String)), rejected: Schema.optionalKey(Schema.Boolean) }));
const encodeRecord = Schema.encodeEffect(RecordFile);

const VcpkgIntrospection = Schema.Struct({
    tripletRoots: Schema.Array(Schema.String),
    triplets: Schema.Array(Schema.String),
    ports: Schema.Array(
        Schema.Struct({
            name: Schema.String,
            root: Schema.String,
            directory: Schema.String,
            artifacts: Schema.Array(Schema.String),
        }),
    ),
});

const Index = Schema.fromJsonString(Schema.Struct({ reply: Schema.Struct({ [CLIENT]: Schema.optionalKey(Schema.Struct(Struct.Record(KINDS, Schema.Struct({ jsonFile: Schema.String })))) }) }));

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

class SourceFile extends Schema.Opaque<SourceFile>()(Schema.Struct({ path: Schema.String, isGenerated: Schema.optionalKey(Schema.Boolean), fileSetIndexes: Schema.Int.pipe(Schema.Array, Schema.optionalKey) })) {}

const SourceFiles = SourceFile.pipe(Schema.Array, Schema.optionalKey);
const Includes = Schema.Struct({ path: Schema.String }).pipe(Schema.Array, Schema.optionalKey);

const Target = Schema.fromJsonString(
    Schema.Struct({
        id: Schema.String,
        name: Schema.String,
        type: Schema.optionalKey(Schema.String),
        ...Struct.Record(['abstract', 'imported'], Schema.optionalKey(Schema.Boolean)),
        backtrace: Schema.optionalKey(Schema.Int),
        backtraceGraph: BacktraceGraph,
        paths: Schema.optionalKey(Schema.Struct({ build: Schema.String, source: Schema.String })),
        artifacts: Schema.Struct({ path: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
        compileGroups: Schema.Struct({ language: Schema.String, includes: Includes }).pipe(Schema.Array, Schema.optionalKey),
        interfaceIncludes: Includes,
        fileSets: Schema.Struct({ name: Schema.String, visibility: Schema.Literals(['PRIVATE', 'PUBLIC', 'INTERFACE']), sources: SourceFiles }).pipe(Schema.Array, Schema.optionalKey),
        link: Schema.optionalKey(Schema.Struct({ commandFragments: Schema.Struct({ fragment: Schema.String, role: Schema.String }).pipe(Schema.Array, Schema.optionalKey) })),
        ...Struct.Record(
            ['linkLibraries', 'interfaceLinkLibraries', 'compileDependencies', 'interfaceCompileDependencies', 'objectDependencies', 'orderDependencies', 'dependencies'],
            Schema.Struct({ id: Schema.optionalKey(Schema.String), backtrace: Schema.optionalKey(Schema.Int) }).pipe(Schema.Array, Schema.optionalKey),
        ),
        ...Struct.Record(['sources', 'interfaceSources'], SourceFiles),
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
const decodeTrace = Schema.decodeOption(Schema.fromJsonString(Schema.Struct({ file: Schema.String })));
const Overlays = Schema.Struct(Record.map(OVERLAYS, () => Schema.String.pipe(Schema.Array, Schema.optionalKey)));
const Registries = Schema.fromJsonString(Schema.Struct({ ...Overlays.fields, ...Struct.Record(['configuration', 'vcpkg-configuration'], Schema.optionalKey(Overlays)) }));
const Port = Schema.fromJsonString(Schema.Struct({ name: Schema.String }));

const InstalledPorts = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Struct({ package_name: Schema.String, triplet: Schema.String })));
const PortFiles = Schema.fromJsonString(Schema.Struct({ results: Schema.Record(Schema.String, Schema.Struct({ owns: Schema.Array(Schema.String) })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const sourceFiles = (files: readonly SourceFile[], source: (path: string) => string) =>
    Array.dedupe(
        files
            .values()
            .filter(({ isGenerated }) => isGenerated !== true)
            .map(({ path }) => source(path)),
    );

const collectStrings = (value: unknown): readonly string[] =>
    Match.value(value).pipe(
        Match.when(Predicate.isString, (text) => [text]),
        Match.when(globalThis.Array.isArray, (items) => items.flatMap(collectStrings)),
        Match.when(Predicate.isObject, (record) => Record.values(record).flatMap(collectStrings)),
        Match.orElse(() => Array.empty<string>()),
    );

const envRefs = (text: string) => [...text.matchAll(ENV_REF)].flatMap(({ groups = {} }) => Array.fromNullishOr(groups['name']).map((name) => ({ name, penv: groups['kind'] === 'penv' })));

const presetLineage = (byName: ReadonlyMap<string, Preset>, name: string, visited: ReadonlySet<string> = new Set()): readonly Preset[] => {
    const preset = byName.get(name);
    return preset === undefined || visited.has(name) ? [] : [preset, ...Array.ensure(preset.inherits ?? []).flatMap((parent) => presetLineage(byName, parent, new Set(visited).add(name)))];
};

const presetEnvironment = (presets: readonly Preset[]) => Record.fromEntries(presets.toReversed().flatMap(({ environment = {} }) => Record.toEntries(environment)));

const complement = (platforms: readonly (typeof NxWorkspace.Platform.Type)[]) => NxWorkspace.Platform.literals.filter((each) => !platforms.includes(each));
const compared = (lhs: string, rhs: string) =>
    Option.map(
        Array.findFirst([[lhs, rhs] as const, [rhs, lhs] as const], ([macro, name]) => (macro === HOST_SYSTEM ? Record.get(SYSTEMS, name) : Option.none())),
        Array.of,
    );
const searched = (string: string, list: readonly string[]) => (string === HOST_SYSTEM ? Option.some(Array.dedupe(Array.filterMap(list, (name) => Result.fromOption(Record.get(SYSTEMS, name), Function.constVoid)))) : Option.none());
const enabledPlatforms: (condition: Condition) => Option.Option<readonly (typeof NxWorkspace.Platform.Type)[]> = Condition.matchOrElse(
    {
        equals: ({ lhs, rhs }) => compared(lhs, rhs),
        notEquals: ({ lhs, rhs }) => Option.map(compared(lhs, rhs), complement),
        inList: ({ string, list }) => searched(string, list),
        notInList: ({ string, list }) => Option.map(searched(string, list), complement),
        allOf: ({ conditions }) =>
            Option.map(
                Option.liftPredicate(
                    Array.filterMap(conditions, (each) => Result.fromOption(enabledPlatforms(each), Function.constVoid)),
                    Array.isArrayNonEmpty,
                ),
                (sets) => sets.reduce((left, right) => Array.intersection(left, right)),
            ),
        anyOf: ({ conditions }) => Option.map(Option.all(conditions.map(enabledPlatforms)), (sets) => Array.dedupe(sets.flat())),
        not: ({ condition }) => Option.map(enabledPlatforms(condition), complement),
    },
    () => Option.none(),
);

const locate = Effect.fnUntraced(
    function* (record: string) {
        const fs = yield* FileSystem.FileSystem;
        const { folder } = yield* NxWorkspace.decodeFile(RecordFile, record);
        const reply = join(folder, '.cmake/api/v1/reply');
        const names = (yield* fs.readDirectory(reply)).toSorted();
        const newest = (kind: string) => names.findLast(String.startsWith(`${kind}-`))?.slice(kind.length);
        const stamp = yield* Effect.fromNullishOr(newest('index'));
        const error = newest('error') ?? stamp;
        return { folder, reply, index: `index${stamp}`, ...(error > stamp && { failed: join(reply, `error${error}`) }) };
    },
    Effect.catchReason('PlatformError', 'NotFound', (_, cause) => new Cause.NoSuchElementError(cause.message)),
);

// --- [SERVICES] ------------------------------------------------------------------------

class CMakeTree extends Data.Class<{ readonly workspaceRoot: string; readonly tree: string }> {
    static readonly PresetStep = Schema.Struct({
        configure: Schema.String.annotate({ description: 'Configure preset run first' }),
        build: Schema.NonEmptyArray(Schema.String).pipe(Schema.optionalKey).annotate({ description: 'cmake --build preset or folder for the targets of the project' }),
    });

    // --- [RECORDS]

    get records() {
        return NxWorkspace.dataDirectory(this.workspaceRoot, 'cpp', hashArray([this.tree]));
    }

    prune(declared: ReadonlySet<string>) {
        const { records } = this;
        return FileSystem.FileSystem.use((fs) =>
            NxWorkspace.list(records).pipe(
                Effect.flatMap(
                    Effect.forEach(
                        (entry) =>
                            NxWorkspace.decodeFile(RecordFile, entry, { root: records }).pipe(
                                Effect.filterOrFail(({ preset }) => declared.has(preset)),
                                Effect.catch(() => fs.remove(join(records, entry), { force: true })),
                            ),
                        { concurrency: 'unbounded', discard: true },
                    ),
                ),
            ),
        );
    }

    // --- [PRESETS]

    get presets() {
        const { workspaceRoot, tree, records } = this;
        const follow = (file: string, seen: ReadonlySet<string> = new Set()): Effect.Effect<readonly (readonly [string, Presets])[], PlatformError.PlatformError | NxError, FileSystem.FileSystem> =>
            seen.has(file)
                ? Effect.succeed([])
                : NxWorkspace.decodeFile(Presets, file, { root: workspaceRoot }).pipe(
                      Effect.flatMap((presets) => {
                          const source = join(workspaceRoot, tree);
                          const folder = join(workspaceRoot, posix.dirname(file));
                          const macros: Record.ReadonlyRecord<string, string> = { sourceDir: source, sourceParentDir: dirname(source), sourceDirName: basename(source), fileDir: folder, hostSystemName: type().replace(/^Windows_NT$/u, 'Windows'), pathListSep: delimiter, dollar: '$' };
                          return Effect.forEach(presets.include ?? [], (at) =>
                              follow(
                                  NxWorkspace.relativize(
                                      workspaceRoot,
                                      resolve(
                                          folder,
                                          at.replaceAll(MACRO, (macro, penv: string | undefined, name: string) => (penv === undefined ? (macros[name] ?? macro) : (env[name] ?? ''))),
                                      ),
                                  ),
                                  new Set(seen).add(file),
                              ),
                          ).pipe(Effect.map((nested) => [[file, presets] as const, ...nested.flat()]));
                      }),
                  );
        return Effect.gen(function* () {
            const user = posix.join(tree, 'CMakeUserPresets.json');
            const project = yield* follow(posix.join(tree, 'CMakePresets.json'));
            const read = Record.fromEntries([...project, ...(yield* follow(user).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed([]))))]);
            const named = (kind: (typeof STEPS)[number]) => new Map(Record.values(read).flatMap((presets) => (presets[`${kind}Presets`] ?? []).map((preset) => [preset.name, preset] as const)));
            const kinds = { configure: named('configure'), build: named('build'), test: named('test'), package: named('package') };
            const stated = <K extends 'condition' | 'configurePreset' | 'inheritConfigureEnvironment'>(kind: (typeof STEPS)[number], name: string, key: K) => Array.findFirst(presetLineage(kinds[kind], name), (preset) => Option.fromUndefinedOr(preset[key]));
            const included = Record.values(read)
                .flatMap(({ include = [] }) => include.flatMap(envRefs))
                .filter(Struct.get('penv'));
            return {
                read,
                user,
                tracked: project.map(([file]) => file),
                declared: new Set(kinds.configure.keys()),
                lineage: (name: string) => Array.dedupe(presetLineage(kinds.configure, name).map(Struct.get('name'))),
                platforms: (name: string) => stated('configure', name, 'condition').pipe(Option.flatMap(Option.fromNullOr), Option.flatMap(enabledPlatforms)),
                step: (kind: Exclude<(typeof STEPS)[number], 'configure'>, configure: string, shown: ReadonlyMap<string, ReadonlySet<string>>) => [...kinds[kind].values()].find(({ name }) => shown.get(kind)?.has(name) === true && Option.contains(stated(kind, name, 'configurePreset'), configure))?.name,
                testEnvironment: (test: string, configure: string) => {
                    const [preset, ...inherited] = presetLineage(kinds.test, test);
                    const values = { ...presetEnvironment(inherited), ...(!Option.contains(stated('test', test, 'inheritConfigureEnvironment'), false) && presetEnvironment(presetLineage(kinds.configure, configure))), ...preset?.environment };
                    return Array.dedupe(
                        Record.values(values)
                            .filter(Predicate.isString)
                            .flatMap(envRefs)
                            .filter(({ name, penv }) => penv || !Predicate.isString(values[name]))
                            .map(Struct.get('name')),
                    );
                },
                record: (name: string) => {
                    const chain = Array.dedupe(presetLineage(kinds.configure, name));
                    const own = new Set(chain.flatMap(({ environment = {} }) => Record.keys(environment)));
                    const variables = Array.dedupe(
                        [
                            ...included,
                            ...chain
                                .flatMap(collectStrings)
                                .flatMap(envRefs)
                                .filter((each) => each.penv || !own.has(each.name)),
                        ].map(Struct.get('name')),
                    ).toSorted();
                    return join(records, `${hashArray([tree, name, ...variables.map((each) => `${each}=${env[each] ?? ''}`)])}.json`);
                },
                environment: Array.dedupe([...collectStrings(read).flatMap(envRefs).map(Struct.get('name')), ...Record.values(OVERLAYS)]),
            };
        });
    }

    // --- [REPLIES]

    reply(record: string) {
        const { workspaceRoot, tree } = this;
        const cwd = join(workspaceRoot, tree);
        return Effect.repeat(
            locate(record).pipe(
                Effect.flatMap((located) =>
                    Effect.gen(function* () {
                        const fs = yield* FileSystem.FileSystem;
                        const read = <S extends Schema.Top>(schema: S, { jsonFile }: { readonly jsonFile: string }) => NxWorkspace.decodeFile(schema, join(located.reply, jsonFile));
                        const configured = yield* fs.stat(join(located.reply, located.index));
                        const kinds = yield* Effect.flatMap(read(Index, { jsonFile: located.index }), ({ reply }) => Effect.fromNullishOr(reply[CLIENT]));
                        const [{ paths, configurations }, files, { toolchains }, { entries }] = yield* Effect.all([read(Codemodel, kinds['codemodel-v2']), read(CMakeFiles, kinds['cmakeFiles-v1']), read(Toolchains, kinds['toolchains-v1']), read(Cache, kinds['cache-v2'])], { concurrency: 'unbounded' });
                        const source = (at: string) => NxWorkspace.relativize(workspaceRoot, resolve(paths.source, at));
                        const built = (at: string) => NxWorkspace.relativize(workspaceRoot, resolve(paths.build, at));
                        const recorded = Array.dedupe(files.inputs.filter(({ isGenerated, isCMake }) => isGenerated !== true && isCMake !== true).map(({ path }) => source(path)));
                        const globbed = (files.globsDependent ?? []).map((dependency) => ({
                            glob: source(dependency.recurse === true ? join(dirname(dependency.expression), '**', basename(dependency.expression)) : dependency.expression),
                            matched: dependency.paths.map((path) => source(join(...Array.fromNullishOr(dependency.relative), path))),
                        }));
                        const directories = configurations[0].directories.map((directory) => ({ root: source(directory.source), directory: built(directory.build), install: directory.hasInstallRule === true }));
                        const projects = configurations[0].projects.flatMap(({ name, directoryIndexes }) => {
                            const owned = directoryIndexes.flatMap((at) => Array.fromNullishOr(directories[at]));
                            return Array.take(owned, 1).map((top) => ({ ...top, name, directories: owned }));
                        });
                        const targets = yield* Effect.forEach(
                            configurations.flatMap((configuration) => [...configuration.targets, ...(configuration.abstractTargets ?? [])]),
                            (listed) =>
                                Effect.zipWith(read(Target, listed), Effect.fromNullishOr(projects[listed.projectIndex]), (target, { root }) => {
                                    const {
                                        sources = [],
                                        interfaceSources = [],
                                        fileSets = [],
                                        interfaceIncludes = [],
                                        compileGroups = [],
                                        link,
                                        backtraceGraph: { nodes, files: listFiles },
                                    } = target;
                                    const declared = fileSets.flatMap((set) => set.sources ?? []);
                                    const exposed = fileSets.map(({ visibility }) => visibility !== 'PRIVATE');
                                    const exported = fileSets.flatMap((set, index) => (exposed[index] === true ? (set.sources ?? []) : []));
                                    const publicSources = sources.filter(({ fileSetIndexes = [] }) => fileSetIndexes.some((index) => exposed[index] === true));
                                    const generated = [...fileSets.filter(({ name }) => name === GENERATED_ARTIFACTS).flatMap((set) => set.sources ?? []), ...sources.filter(({ fileSetIndexes = [] }) => fileSetIndexes.some((index) => fileSets[index]?.name === GENERATED_ARTIFACTS))];
                                    const linkPaths = (link?.commandFragments ?? [])
                                        .filter(({ role }) => role === 'flags' || role === 'libraries')
                                        .map(({ fragment }) => fragment.replace(/^"(?<path>.+)"$/u, '$<path>'))
                                        .filter(isAbsolute);
                                    return {
                                        ...target,
                                        root,
                                        files: sourceFiles([...sources, ...interfaceSources, ...declared], source),
                                        interfaceFiles: sourceFiles([...interfaceSources, ...publicSources, ...exported], source),
                                        generatedArtifacts: Array.dedupe(
                                            generated
                                                .values()
                                                .filter(({ isGenerated }) => isGenerated === true)
                                                .map(({ path }) => source(path)),
                                        ).filter(NxWorkspace.isContained),
                                        linkFiles: linkPaths.map(source),
                                        appRuntime: linkPaths.some((path) => APP_RUNTIME.test(path)),
                                        includePaths: compileGroups.flatMap(({ includes = [] }) => includes.map(({ path }) => source(path))),
                                        interfacePaths: interfaceIncludes.map(({ path }) => source(path)),
                                        calledFrom: (at: number | undefined) =>
                                            Array.unfold(at, (index) => Option.map(Option.fromUndefinedOr(nodes[index ?? -1]), ({ file, parent }) => [file, parent] as const))
                                                .slice(-1)
                                                .flatMap((file) => Array.fromNullishOr(listFiles[file]).map(source)),
                                    };
                                }),
                            { concurrency: 'unbounded' },
                        );
                        const defined = targets.filter((target) => target.imported !== true && target.backtraceGraph.nodes[target.backtrace ?? -1]?.command !== undefined);
                        const imported = targets.filter((target) => target.imported === true);
                        const byId = new Map([...defined, ...imported].map((target) => [target.id, target] as const));
                        const variable = (name: string) => Option.fromUndefinedOr(entries.find((entry) => entry.name === name && entry.value.length > 0)?.value);
                        const stated = Option.all({ manifest: variable('VCPKG_MANIFEST_DIR'), installed: variable('VCPKG_INSTALLED_DIR'), triplet: variable('VCPKG_TARGET_TRIPLET') });
                        return {
                            ...located,
                            buildType: Option.getOrUndefined(variable('CMAKE_BUILD_TYPE')),
                            installPrefix: variable('CMAKE_INSTALL_PREFIX'),
                            source,
                            built,
                            projects,
                            recorded,
                            globbed,
                            drift: Effect.fnUntraced(function* <E>(list: (globs: readonly string[]) => Effect.Effect<readonly (readonly string[])[], E>) {
                                const inputs = new Set(recorded);
                                const listed = globbed.filter(({ glob }) => NxWorkspace.isContained(glob));
                                const [held, found] = yield* Effect.all(
                                    [
                                        Effect.forEach(
                                            Array.dedupe([...recorded, ...globbed.flatMap(Struct.get('matched'))]),
                                            (at) =>
                                                fs.stat(join(workspaceRoot, at)).pipe(
                                                    Effect.map(({ mtime }) => (inputs.has(at) && Option.exists(mtime, (edited) => Option.exists(configured.mtime, (written) => Order.isGreaterThan(Order.Date)(edited, written))) ? [{ change: 'changed', at } as const] : [])),
                                                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed([{ change: 'vanished', at } as const])),
                                                ),
                                            { concurrency: 'unbounded' },
                                        ),
                                        list(listed.map(Struct.get('glob'))),
                                    ],
                                    { concurrency: 'unbounded' },
                                );
                                return [
                                    ...held.flat(),
                                    ...Array.zipWith(listed, found, ({ matched }, current) => Array.difference(current, matched))
                                        .flat()
                                        .map((at) => ({ change: 'added', at }) as const),
                                ];
                            }),
                            targets: defined,
                            imported,
                            byId,
                            executables: (hostPackages: Record.ReadonlyRecord<string, string> = {}) => {
                                const linked = [...byId.values()];
                                const graph = Reach(
                                    linked,
                                    linked.flatMap((target) => [...(target.dependencies ?? []), ...(target.linkLibraries ?? []), ...(target.interfaceLinkLibraries ?? [])].flatMap(({ id = '' }) => Array.fromNullishOr(byId.get(id))).map((dependency) => [target, dependency] as const)),
                                );
                                const reachable = (seeds: Predicate.Predicate<(typeof linked)[number]>) => new Set(graph.reach(linked.filter(seeds), 'incoming'));
                                const packaged = (target: (typeof linked)[number], accepts: Predicate.Predicate<string>) => Option.exists(String.indexOf('::')(target.name), (end) => accepts(target.name.slice(0, end)));
                                const benchmarked = reachable((target) => target.imported === true && BENCHMARK_TARGETS.has(target.name));
                                const hosts = [
                                    ...Array.dedupe(Record.values(hostPackages)).map((host) => ({ host, reached: reachable((target) => packaged(target, (dependency) => hostPackages[dependency] === host)) })),
                                    {
                                        host: 'metal',
                                        reached: reachable((target) => target.files.some((at) => posix.extname(at) === '.metal') || packaged(target, (dependency) => GPU_PACKAGES.has(dependency)) || GPU_LINK.test((target.link?.commandFragments ?? []).map(Struct.get('fragment')).join(' '))),
                                    },
                                ];
                                return Array.groupBy(
                                    defined
                                        .filter((target) => target.type === 'EXECUTABLE' && target.abstract !== true)
                                        .map((target) => ({ root: target.root, artifacts: target.artifacts ?? [], benchmark: benchmarked.has(target), host: Array.findFirst(hosts, ({ reached }) => reached.has(target)).pipe(Option.map(Struct.get('host')), Option.getOrUndefined) })),
                                    Struct.get('root'),
                                );
                            },
                            tidy: toolchains.flatMap(({ language }) =>
                                Option.toArray(variable(`CMAKE_${language}_CLANG_TIDY`)).map((launcher) => ({
                                    language,
                                    launcher,
                                    config: Option.liftPredicate(parseArgs({ args: launcher.replaceAll(/(?<=^|;)-(?!-)/gu, '--').split(';'), options: { 'config-file': { type: 'string' } }, strict: false, allowPositionals: true }).values['config-file'], Predicate.isString).pipe(
                                        Option.map((at) => NxWorkspace.relativize(workspaceRoot, resolve(located.folder, at))),
                                    ),
                                    fixesDir: Option.getOrUndefined(variable(`CMAKE_${language}_CLANG_TIDY_EXPORT_FIXES_DIR`)),
                                })),
                            ),
                            cachePatterns: Option.toArray(variable('VCPKG_INSTALL_OPTIONS'))
                                .flatMap(String.split(';'))
                                .flatMap((flag) => Array.fromNullishOr(/^--x-(?:buildtrees|packages)-root=(?<dir>.+)$/u.exec(flag)?.groups?.['dir']))
                                .map(source)
                                .filter(NxWorkspace.isContained),
                            manifest: Option.map(stated, ({ manifest, installed }) => ({ manifest: source(join(manifest, 'vcpkg.json')), configuration: join(manifest, 'vcpkg-configuration.json'), installed: source(installed) })),
                            tested: Effect.forEach(
                                directories.map(Struct.get('directory')),
                                (directory) => {
                                    const file = join(workspaceRoot, directory, 'CTestTestfile.cmake');
                                    return NxWorkspace.read(file).pipe(Effect.map(Option.filter((text) => new CMakeLists({ text, file }).calls('add_test', 'include'))), Effect.map(Option.map((text) => [directory, APP_RUNTIME.test(text)] as const)));
                                },
                                { concurrency: 'unbounded' },
                            ).pipe(Effect.map((found) => new Map(Array.getSomes(found)))),
                            vcpkg: stated.pipe(
                                Option.map(
                                    Effect.fnUntraced(function* ({ manifest, installed, triplet }) {
                                        const registries = Array.getSomes(yield* Effect.forEach(['vcpkg.json', 'vcpkg-configuration.json'], (file) => NxWorkspace.decodeOptionalFile(Registries, join(manifest, file)), { concurrency: 'unbounded' }));
                                        const declared = registries.flatMap((each) => [each.configuration, each['vcpkg-configuration'], each]).filter(Predicate.isNotUndefined);
                                        const overlay = Record.map(OVERLAYS, (name, key) =>
                                            Array.dedupe([
                                                ...[...Option.toArray(variable(name)).flatMap(String.split(';')), ...(env[name] ?? '').split(delimiter)]
                                                    .values()
                                                    .filter(String.isNonEmpty)
                                                    .map((at) => resolve(cwd, at)),
                                                ...declared.flatMap((held) => (held[key] ?? []).map((at) => resolve(manifest, at))),
                                            ]),
                                        );
                                        const active = Array.dedupe([triplet, ...Option.toArray(variable('VCPKG_HOST_TRIPLET'))]);
                                        const triplets = Array.getSomes(
                                            yield* Effect.forEach(
                                                active,
                                                (name) =>
                                                    Effect.findFirst(
                                                        overlay['overlay-triplets'].map((dir) => join(dir, `${name}.cmake`)),
                                                        (file) => fs.exists(file),
                                                    ),
                                                { concurrency: 'unbounded' },
                                            ),
                                        );
                                        const overlayPortManifests = (yield* Effect.forEach(
                                            overlay['overlay-ports'],
                                            (dir) =>
                                                fs.readDirectory(dir).pipe(
                                                    Effect.map((portEntries) => [join(dir, 'vcpkg.json'), ...portEntries.map((entry) => join(dir, entry, 'vcpkg.json'))]),
                                                    Effect.orElseSucceed(() => [join(dir, 'vcpkg.json')]),
                                                ),
                                            { concurrency: 'unbounded' },
                                        ))
                                            .flat()
                                            .toSorted();
                                        const overlayTripletFiles = (yield* Effect.forEach(
                                            overlay['overlay-triplets'],
                                            (dir) =>
                                                fs.readDirectory(dir).pipe(
                                                    Effect.map((tripletEntries) => tripletEntries.flatMap((entry) => (entry.endsWith('.cmake') ? [join(dir, entry)] : []))),
                                                    Effect.orElseSucceed(Array.empty<string>),
                                                ),
                                            { concurrency: 'unbounded' },
                                        ))
                                            .flat()
                                            .toSorted();
                                        const vcpkgCache = NxWorkspace.cache({ workspaceRoot, name: 'cpp-vcpkg', schema: VcpkgIntrospection });
                                        const vcpkgStamp = hashArray([
                                            hashFile(join(manifest, 'vcpkg.json')) ?? '',
                                            hashFile(join(manifest, 'vcpkg-configuration.json')) ?? '',
                                            hashFile(join(installed, 'vcpkg', 'status')) ?? '',
                                            ...triplets.map((file) => hashFile(file) ?? ''),
                                            ...overlay['overlay-ports'],
                                            ...overlayPortManifests.map((file) => `${file}:${hashFile(file) ?? ''}`),
                                            ...overlay['overlay-triplets'],
                                            ...overlayTripletFiles.map((file) => `${file}:${hashFile(file) ?? ''}`),
                                        ]);
                                        return yield* vcpkgCache.read(
                                            { manifest: source(manifest), installed: source(installed), active },
                                            vcpkgStamp,
                                            Effect.gen(function* () {
                                                const list = <S extends Schema.Top>(schema: S, command: string, words: readonly string[]) =>
                                                    run(['vcpkg', command, '--x-json', '--x-wait-for-lock', `--x-install-root=${installed}`, ...words], { cwd }).pipe(Effect.flatMap(({ stdout }) => NxWorkspace.decode(schema, `vcpkg ${command} --x-install-root=${installed}`)(stdout)));
                                                const traces = yield* Effect.forEach(triplets, (file) => run(['cmake', '--trace-format=json-v1', '-P', file], { cwd: dirname(file) }).pipe(Effect.catchTag('ExitError', Effect.succeed)), { concurrency: 'unbounded' });
                                                const listed = yield* Array.isReadonlyArrayNonEmpty(overlay['overlay-ports']) ? Effect.asSome(list(InstalledPorts, 'list', [])) : Effect.succeedNone;
                                                const specs = Array.dedupeWith(
                                                    Option.toArray(listed)
                                                        .flatMap(Record.values)
                                                        .filter((spec) => active.includes(spec.triplet)),
                                                    (left, right) => left.package_name === right.package_name && left.triplet === right.triplet,
                                                );
                                                const candidates = Array.cartesian(specs, overlay['overlay-ports']).flatMap(([spec, dir]) => [dir, join(dir, spec.package_name)].map((root) => ({ name: spec.package_name, triplet: spec.triplet, root })));
                                                const found = Array.dedupeWith(
                                                    yield* Effect.filter(
                                                        candidates,
                                                        ({ name, root }) =>
                                                            Effect.map(
                                                                NxWorkspace.decodeOptionalFile(Port, join(root, 'vcpkg.json')),
                                                                Option.exists((port) => port.name === name),
                                                            ),
                                                        { concurrency: 'unbounded' },
                                                    ),
                                                    (left, right) => left.name === right.name && left.triplet === right.triplet,
                                                );
                                                const info = yield* Array.isReadonlyArrayNonEmpty(found) ? Effect.asSome(list(PortFiles, 'x-package-info', ['--x-installed', ...found.map((spec) => `${spec.name}:${spec.triplet}`)])) : Effect.succeedNone;
                                                const owned = found.map((spec) => ({
                                                    ...spec,
                                                    owns: info.pipe(
                                                        Option.flatMapNullishOr(({ results }) => results[`${spec.name}:${spec.triplet}`]?.owns),
                                                        Option.getOrElse(Array.empty<string>),
                                                    ),
                                                }));
                                                return {
                                                    tripletRoots: overlay['overlay-triplets'].map(source),
                                                    triplets: Array.dedupe([
                                                        ...triplets,
                                                        ...traces
                                                            .flatMap(({ stderr }) => stderr.split('\n'))
                                                            .flatMap((line) => Option.toArray(decodeTrace(line)))
                                                            .map(Struct.get('file')),
                                                    ]).map(source),
                                                    ports: Record.values(Array.groupBy(owned, Struct.get('root'))).map((group) => ({
                                                        name: group[0].name,
                                                        root: source(group[0].root),
                                                        directory: source(installed),
                                                        artifacts: Array.dedupe(group.flatMap(Struct.get('owns')))
                                                            .filter((entry) => !entry.endsWith('/'))
                                                            .map((entry) => source(join(installed, entry))),
                                                    })),
                                                };
                                            }),
                                        );
                                    }),
                                ),
                                Effect.transposeOption,
                            ),
                        };
                    }).pipe(
                        Effect.asSome,
                        Effect.catchReason('PlatformError', 'NotFound', (_, missing) =>
                            locate(record).pipe(
                                Effect.filterOrFail(
                                    ({ index }) => index !== located.index,
                                    () => missing,
                                ),
                                Effect.as(Option.none()),
                            ),
                        ),
                    ),
                ),
            ),
            { until: (attempt) => Option.isSome(attempt) },
        ).pipe(Effect.map(Struct.get('value')));
    }

    exclusive<A, E, R>(operation: Effect.Effect<A, E, R>, scope?: string) {
        const path = scope === undefined ? `${this.records}.lock` : join(this.records, `${hashArray([scope])}.lock`);
        return Effect.acquireRelease(
            Effect.gen(function* () {
                const fs = yield* FileSystem.FileSystem;
                yield* fs.makeDirectory(dirname(path), { recursive: true });
                const lock = new FileLock(path);
                yield* Effect.repeat(
                    Effect.sync(() => lock.tryLock()),
                    {
                        until: (held) =>
                            held ||
                            Effect.as(
                                Effect.promise(() => lock.wait()),
                                false,
                            ),
                    },
                );
                return lock;
            }),
            (lock) => Effect.sync(() => lock.unlock()),
        ).pipe(Effect.andThen(operation), Effect.scoped);
    }

    configure(root: string, preset: string, words: readonly string[]) {
        const { workspaceRoot, tree, presets } = this;
        return Effect.gen({ self: this }, function* () {
            const configuration = yield* presets;
            const record = configuration.record(preset);
            const fs = yield* FileSystem.FileSystem;
            const pathDirs = (env['PATH'] ?? '').split(delimiter).filter(String.isNonEmpty);
            const resolveTool = (program: string) =>
                Effect.findFirst(
                    pathDirs.map((dir) => join(dir, platform === 'win32' ? `${program}.exe` : program)),
                    (candidate) => fs.exists(candidate),
                ).pipe(
                    Effect.flatMap(
                        Option.match({
                            onNone: () => Effect.succeedNone,
                            onSome: (found) =>
                                fs.realPath(found).pipe(
                                    Effect.orElseSucceed(() => found),
                                    Effect.asSome,
                                ),
                        }),
                    ),
                );
            const [sccache, resolvedTools] = yield* Effect.all(
                [env['NX_CPP_NO_SCCACHE'] === '1' ? Effect.succeedNone : resolveTool('sccache'), Effect.forEach(TOOLCHAIN_EXECUTABLES, (program) => Effect.map(resolveTool(program), (resolved) => `${program}=${Option.getOrElse(resolved, () => '')}`), { concurrency: 'unbounded' })],
                { concurrency: 'unbounded' },
            );
            const launchers = LAUNCHER_LANGUAGES.map((lang) => {
                const cmakeVar = `CMAKE_${lang}_COMPILER_LAUNCHER`;
                const effective = env[cmakeVar] ?? Option.getOrElse(sccache, () => '');
                return { lang, cmakeVar, effective };
            });
            const firstEnv = (...names: readonly string[]) =>
                Array.findFirst(
                    names.map((name) => env[name]),
                    (value): value is string => value !== undefined && String.isNonEmpty(value),
                );
            const vcpkgSources = firstEnv('VCPKG_BINARY_SOURCES').pipe(
                Option.match({
                    onSome: () => ({}),
                    onNone: () =>
                        firstEnv('R2_VCPKG_URL', 'VCPKG_BINARY_CACHE_BUCKET').pipe(
                            Option.match({
                                onNone: () => ({}),
                                onSome: (target) => {
                                    const mode = env['VCPKG_BINARY_CACHE_READ_ONLY'] === 'true' ? 'read' : 'readwrite';
                                    const auth = firstEnv('R2_VCPKG_TOKEN', 'VCPKG_BINARY_CACHE_TOKEN').pipe(
                                        Option.map((token) => `,Authorization: Bearer ${token}`),
                                        Option.getOrElse(() => ''),
                                    );
                                    const remote = Match.value(target).pipe(
                                        Match.when(
                                            (value) => /^https?:\/\//u.test(value),
                                            (value) => `http,${value.includes('{sha}') ? value : `${value.replaceAll(/\/+$/gu, '')}/{triplet}/{name}/{version}/{sha}`},${mode}${auth}`,
                                        ),
                                        Match.when(String.startsWith('s3://'), (value) => `x-aws,${value.replaceAll(/\/+$/gu, '')}/,${mode}`),
                                        Match.orElse((value) => `x-aws,s3://${value.replaceAll(/^\/+|\/+$/gu, '')}/vcpkg/,${mode}`),
                                    );
                                    return { VCPKG_BINARY_SOURCES: `clear;default,readwrite;${remote}` };
                                },
                            }),
                        ),
                }),
            );
            const cacheEnv: Record.ReadonlyRecord<string, string> = {
                ...Record.fromEntries(launchers.flatMap(({ cmakeVar, effective }) => (env[cmakeVar] === undefined && String.isNonEmpty(effective) ? [[cmakeVar, effective] as const] : []))),
                ...vcpkgSources,
            };
            const launcherEnv = Record.fromEntries(launchers.map(({ lang, effective }) => [`NX_CPP_${lang}_COMPILER_LAUNCHER`, effective] as const));
            const stamp =
                words.length === 0
                    ? hashArray([
                          record,
                          hashObject(configuration.read),
                          ...resolvedTools,
                          ...launchers.map(({ cmakeVar, effective }) => `${cmakeVar}=${effective}`),
                          ...Array.dedupe([...configuration.environment, 'CMAKE_SYSTEM_ENVIRONMENT_ID', 'CC', 'CXX', 'SDKROOT', 'DEVELOPER_DIR', 'TOOLCHAINS', 'VCPKG_BINARY_SOURCES']).map((name) => `${name}=${cacheEnv[name] ?? env[name] ?? ''}`),
                      ])
                    : undefined;
            const previous = yield* stamp === undefined
                ? Effect.succeedNone
                : NxWorkspace.decodeFile(RecordFile, record).pipe(
                      Effect.filterOrFail((entry) => entry.stamp === stamp && entry.rejected !== true),
                      Effect.option,
                  );
            const prepared = yield* Effect.fromOption(previous).pipe(
                Effect.flatMap(({ index }) => this.reply(record).pipe(Effect.filterOrFail((latest) => latest.failed === undefined && index === latest.index))),
                Effect.tap(({ drift }) => drift((patterns) => Effect.forEach(patterns, (query) => Effect.promise(() => globWithWorkspaceContext(workspaceRoot, [query])))).pipe(Effect.filterOrFail(Array.isReadonlyArrayEmpty))),
                Effect.tap(({ folder, manifest }) => Effect.forEach([join(folder, 'CMakeCache.txt'), join(folder, 'CMakeFiles'), ...Option.toArray(manifest).map(({ installed }) => resolve(workspaceRoot, installed))], (path) => fs.access(path), { discard: true })),
                Effect.option,
            );
            const configure = run(['cmake', '--preset', preset, '-C', fileURLToPath(import.meta.resolve('#/executors/cmake/file-api.cmake')), ...words], {
                cwd: join(workspaceRoot, tree),
                env: { ...cacheEnv, ...launcherEnv, NX_CPP_RECORD: record, NX_CPP_PRESET: preset, NX_CPP_QUERIES: KINDS.map((kind) => `${CLIENT}/${kind}`).join(';') },
                stdout: 'inherit',
                stderr: 'inherit',
            }).pipe(
                Effect.onExit((exit) =>
                    locate(record).pipe(
                        Effect.flatMap((located) => encodeRecord({ preset, ...located, ...(stamp !== undefined && { stamp, rejected: Exit.isFailure(exit) }) })),
                        Effect.flatMap((encoded) => fs.writeFileString(`${record}.tmp`, encoded)),
                        Effect.andThen(fs.rename(`${record}.tmp`, record)),
                        Effect.ignore,
                    ),
                ),
                Effect.andThen(this.reply(record)),
            );
            const { folder, projects, targets, tidy, installPrefix } = yield* Option.match(prepared, { onSome: Effect.succeed, onNone: () => configure });
            const own = targets.filter((target) => target.root === root && target.abstract !== true);
            const languages = new Set(own.flatMap(({ compileGroups = [] }) => compileGroups.map(Struct.get('language'))));
            const members = Array.dedupe([...own.flatMap((target) => Array.fromNullishOr(target.paths?.build)).map((at) => resolve(folder, at)), ...projects.filter((project) => project.root === root).map(({ directory }) => resolve(workspaceRoot, directory))]);
            return {
                installPrefix,
                projectRoots: Array.dedupe(projects.map(Struct.get('root'))),
                fixesDirs: Array.dedupe(tidy.filter(({ fixesDir, language }) => fixesDir !== undefined && (languages.size === 0 || languages.has(language))).flatMap(({ fixesDir = '' }) => (isAbsolute(fixesDir) ? [fixesDir] : members.map((dir) => resolve(dir, fixesDir))))),
                build: (held: readonly string[], arguments_: readonly string[]) =>
                    Effect.fromOption(Option.liftPredicate(Array.dedupe(own.map(Struct.get('name'))), Array.isArrayNonEmpty), () => new Cause.NoSuchElementError(`${folder}: configure adds no target of ${root}`)).pipe(
                        Effect.flatMap((names) => run(['cmake', '--build', ...held, '--target', ...names, ...arguments_], { cwd: join(workspaceRoot, tree), env: cacheEnv, stdout: 'inherit', stderr: 'inherit' })),
                    ),
            };
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CMakeTree };
