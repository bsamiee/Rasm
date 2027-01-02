import { statSync } from 'node:fs';
import { type } from 'node:os';
import { basename, delimiter, dirname, isAbsolute, join, posix, resolve } from 'node:path';
import process from 'node:process';
import { parseArgs } from 'node:util';
import type { ProjectGraphProjectNode } from '@nx/devkit';
import { findProjectForPath, hashFile, hashObject } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { NxRuntime } from '@rasm/nx/runtime';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { ProcessError } from '@rasm/process/errors';
import { runProcess } from '@rasm/process/run';
import { Array, Bytes, Cache, Cause, Console, Data, Effect, Exit, FileSystem, Filter, Function, identity, Match, Option, pipe, type PlatformError, Predicate, Record, Ref, Schema, SchemaTransformation, Sink, String, Struct } from 'effect';
import { CMakeLists } from '#/cmake-lists';

// --- [VALUES] --------------------------------------------------------------------------

const CLIENT = `client-${basename(NxWorkspace.readPackageManifest(import.meta.url).name)}`;
const UNBOUNDED = { concurrency: 'unbounded' } as const;

const HOSTS = { darwin: 'Darwin', linux: 'Linux', win32: 'Windows' } as const;
const LANGUAGES = ['C', 'CXX', 'OBJC', 'OBJCXX'] as const;
const MANIFESTS = ['vcpkg.json', 'vcpkg-configuration.json'] as const;
const OVERLAYS = { 'overlay-ports': 'VCPKG_OVERLAY_PORTS', 'overlay-triplets': 'VCPKG_OVERLAY_TRIPLETS' } as const;
const STEP_TYPES = ['configure', 'build', 'test', 'package'] as const;
const TIDY_WRAPPERS = new Set(['clang-tidy-cache', 'ctcache']);
const VCPKG_CACHES = ['VCPKG_DEFAULT_BINARY_CACHE', 'VCPKG_DOWNLOADS', 'X_VCPKG_REGISTRIES_CACHE'] as const;

const MACRO = /\$(?<ns>p?env|vendor)?\{(?<name>[^\}]+)\}/gv;
const STATUS = /^\[\d+\/\d+\] .*\r?\n/gmv;
const STEP = /(?=^\[\d+\/\d+\] )/mv;

const IDENTITY = ['CMAKE_SYSTEM_ENVIRONMENT_ID', 'VCPKG_ABI_ENVIRONMENT_ID', 'SDKROOT', 'DEVELOPER_DIR', 'TOOLCHAINS', 'MACOSX_DEPLOYMENT_TARGET', 'LINUX_MULTIARCH_ROOT', 'LDFLAGS', 'CMAKE_GENERATOR', 'CMAKE_GENERATOR_PLATFORM', 'CMAKE_GENERATOR_TOOLSET', 'CMAKE_TOOLCHAIN_FILE'].concat(
    LANGUAGES.flatMap((language) => [language === 'C' ? 'CC' : language, `${language}FLAGS`]),
);

const INITIAL = ['PATH', ...LANGUAGES.map((language) => `CMAKE_${language}_COMPILER_LAUNCHER`), 'TOOLCHAIN_LTO_CACHE_DIR', ...Record.values(OVERLAYS)];

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ALIASES]

type PresetEntry = { readonly preset: typeof Preset.Type; readonly fileDir: string };
type Step = (typeof STEP_TYPES)[number];

// --- [SCHEMAS]

const optBool = Schema.optionalKey(Schema.Boolean);
const optStr = Schema.optionalKey(Schema.String);

const Comparison = Schema.Union([
    Schema.Boolean,
    Schema.Struct({ type: Schema.Literal('const'), value: Schema.Boolean }),
    Schema.Struct({ type: Schema.Literals(['equals', 'notEquals']), ...Struct.Record(['lhs', 'rhs'], Schema.String) }),
    Schema.Struct({ type: Schema.Literals(['inList', 'notInList']), string: Schema.String, list: Schema.Array(Schema.String) }),
    Schema.Struct({ type: Schema.Literals(['matches', 'notMatches']), ...Struct.Record(['string', 'regex'], Schema.String) }),
]);

type Condition = typeof Comparison.Type | { readonly type: 'anyOf' | 'allOf'; readonly conditions: readonly Condition[] } | { readonly type: 'not'; readonly condition: Condition };
const Condition: Schema.Decoder<Condition> = Schema.suspend(() => Schema.Union([Comparison, Schema.Struct({ type: Schema.Literals(['anyOf', 'allOf']), conditions: Schema.Array(Condition) }), Schema.Struct({ type: Schema.Literal('not'), condition: Condition })]));

const CacheValue = Schema.Union([Schema.String, Schema.Boolean]);

const Preset = Schema.Struct({
    name: Schema.String,
    ...Struct.Record(['hidden', 'inheritConfigureEnvironment'], optBool),
    ...Struct.Record(['generator', 'binaryDir', 'configurePreset', 'toolchainFile', 'configuration', 'installDir'], optStr),
    cacheVariables: Schema.Record(Schema.String, Schema.NullOr(Schema.Union([CacheValue, Schema.Struct({ value: CacheValue, type: optStr })]))).pipe(Schema.optionalKey),
    jobs: Schema.optionalKey(Schema.Int),
    execution: Schema.optionalKey(Schema.Struct({ jobs: Schema.optionalKey(Schema.Union([Schema.Int, Schema.Literal('')])) })),
    ...Struct.Record(['architecture', 'toolset'], Schema.Union([Schema.String, Schema.Struct({ value: optStr, strategy: optStr })]).pipe(Schema.optionalKey)),
    inherits: Schema.Union([Schema.String, Schema.Array(Schema.String)]).pipe(Schema.optionalKey),
    environment: Schema.Record(Schema.String, Schema.NullOr(Schema.String)).pipe(Schema.optionalKey),
    condition: Condition.pipe(Schema.NullOr, Schema.optionalKey),
});

const Presets = Schema.Struct({
    include: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    ...Struct.Record(['configurePresets', 'buildPresets', 'testPresets', 'packagePresets'], Preset.pipe(Schema.Array, Schema.optionalKey)),
    workflowPresets: Schema.Struct({ name: Schema.String, steps: Schema.NonEmptyArray(Schema.Struct({ type: Schema.Literals(STEP_TYPES), name: Schema.String })) }).pipe(Schema.Array, Schema.optionalKey),
}).pipe(Schema.fromJsonString);

const TargetRef = Schema.Struct({ jsonFile: Schema.String, projectIndex: Schema.Int });

const Codemodel = Schema.Struct({
    paths: Schema.Struct(Struct.Record(['source', 'build'], Schema.String)),
    configurations: Schema.NonEmptyArray(
        Schema.Struct({
            name: Schema.String,
            directories: Schema.Array(Schema.Struct(Struct.Record(['source', 'build'], Schema.String))),
            projects: Schema.Array(Schema.Struct({ directoryIndexes: Schema.NonEmptyArray(Schema.Int) })),
            targets: Schema.Array(TargetRef),
            abstractTargets: TargetRef.pipe(Schema.Array, Schema.optionalKey),
        }),
    ),
}).pipe(Schema.fromJsonString);

const Target = Schema.Struct({
    ...Struct.Record(['id', 'name'], Schema.String),
    type: optStr,
    ...Struct.Record(['abstract', 'imported'], optBool),
    paths: Schema.optionalKey(Schema.Struct({ build: Schema.String })),
    artifacts: Schema.Struct({ path: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
    ...Struct.Record(['linkLibraries', 'interfaceLinkLibraries', 'dependencies'], Schema.Struct({ id: optStr }).pipe(Schema.Array, Schema.optionalKey)),
}).pipe(Schema.fromJsonString);

const CMakeCache = Schema.fromJsonString(Schema.Struct({ entries: Schema.Array(Schema.Struct(Struct.Record(['name', 'value'], Schema.String))) }));
const Queries = { 'codemodel-v2': Codemodel, 'cache-v2': CMakeCache };
const Index = Schema.fromJsonString(Schema.Struct({ reply: Schema.Struct({ [CLIENT]: Schema.Struct(Struct.Record(Struct.keys(Queries), Schema.Struct({ jsonFile: Schema.String }))).pipe(Schema.optionalKey) }) }));
const CompileCommands = Schema.Struct({ output: Schema.String }).pipe(Schema.Array, Schema.fromJsonString);

const Dependencies = Schema.Union([Schema.String, Schema.Struct({ name: Schema.String, platform: optStr })]).pipe(Schema.Array, Schema.optionalKey);
const Overlays = Schema.Struct(Record.map(OVERLAYS, () => Schema.String.pipe(Schema.Array, Schema.optionalKey)));

const Registries = Schema.Struct({
    ...Overlays.fields,
    ...Struct.Record(['configuration', 'vcpkg-configuration'], Schema.optionalKey(Overlays)),
    dependencies: Dependencies,
    'default-features': Schema.Array(Schema.String).pipe(Schema.optionalKey),
    features: Schema.Record(Schema.String, Schema.Struct({ dependencies: Dependencies })).pipe(Schema.optionalKey),
}).pipe(Schema.fromJsonString);

const Port = Schema.fromJsonString(Schema.Struct({ name: Schema.String, dependencies: Dependencies }));

const Jobs = Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(0));

// --- [CLASSES]

class CMakeTree extends Data.Class<{ readonly workspaceRoot: string; readonly tree: string; readonly environment?: Record.ReadonlyRecord<string, string> }> {
    static readonly benchmarkTargets: ReadonlySet<string> = new Set(['benchmark::benchmark', 'benchmark::benchmark_main']);

    static readonly PresetStep = Schema.Struct({
        configure: Schema.String.annotate({ description: 'Configure preset run first' }),
        build: Schema.Array(Schema.String).check(Schema.isMinLength(1)).pipe(Schema.optionalKey).annotate({ description: 'cmake --build preset or folder for the targets of the project' }),
        targets: Schema.optionalKey(Schema.Array(Schema.String)).annotate({ description: 'Build only these targets, skipping the step when empty' }),
        exclude: Schema.optionalKey(Schema.Array(Schema.String)).annotate({ description: 'Project targets left for separate steps' }),
    });

    get presets() {
        return readPresets(this.workspaceRoot, this.tree, { ...process.env, ...this.environment });
    }

    configure(preset: string, args: readonly string[] = []) {
        const { workspaceRoot, tree } = this;
        const cwd = join(workspaceRoot, tree);
        const commandOptions = { cwd, env: { NINJA_STATUS: '[%f/%t] ', ...this.environment } };
        return Effect.gen({ self: this }, function* () {
            const presets = yield* this.presets;
            const fs = yield* FileSystem.FileSystem;
            const folder = presets.binaryDir(preset);
            const vcpkg = yield* presets.vcpkg(preset);
            const settings = presets.settingsHash(preset, vcpkg.toolchains, args);
            const owned = join('.cmake', CLIENT);
            const markers = join(owned, hashObject([cwd]));
            const queries = join(folder, '.cmake/api/v1/query', CLIENT);
            const locks = [join(folder, owned, 'build.lock'), ...(vcpkg.manifests.length === 0 ? [] : [`${resolve(workspaceRoot, vcpkg.installed)}.lock`])];
            yield* Effect.forEach(locks.toSorted(), NxRuntime.lock, { discard: true });
            const hasSameSettings = Option.contains(yield* NxWorkspace.readOptional(join(folder, markers, preset)), settings);
            const manifest = () => statSync(join(folder, 'build.ninja'), { bigint: true, throwIfNoEntry: false })?.mtimeNs;
            const previous = hasSameSettings && args.length === 0 ? manifest() : undefined;
            const current = previous !== undefined && (yield* fs.exists(join(folder, 'CMakeCache.txt'))) && (yield* NxWorkspace.listOptional(join(folder, '.cmake/api/v1/reply'))).some(String.startsWith('index-'));
            yield* hasSameSettings ? Effect.void : fs.remove(join(folder, markers), { recursive: true, force: true });
            yield* Effect.forEach([...presets.caches(preset), join(folder, markers), queries], (directory) => fs.makeDirectory(resolve(cwd, directory), { recursive: true }), { ...UNBOUNDED, discard: true });
            yield* Effect.forEach(Struct.keys(Queries), (kind) => fs.writeFileString(join(queries, kind), '', { flag: 'a' }), { ...UNBOUNDED, discard: true });
            yield* runProcess(current ? ['cmake', '--build', folder, '--target', 'build.ninja'] : ['cmake', '--preset', preset, ...(hasSameSettings ? [] : ['--fresh']), ...(presets.tidy(preset).length > 0 ? ['-DCMAKE_EXPORT_COMPILE_COMMANDS=ON'] : []), ...args], commandOptions).pipe(
                Effect.tap(({ stdout, stderr }) => print(`${stdout}${stderr}`)),
            );
            yield* presets.generator(preset) === 'Ninja' && (!current || previous !== manifest()) ? runProcess(['ninja', '-C', folder, '-t', 'cleandead'], commandOptions) : Effect.void;
            yield* hasSameSettings ? Effect.void : fs.writeFileString(join(folder, markers, preset), settings);
            const parent = dirname(folder);
            const retired = (yield* fs.glob(posix.join('*', markers, '*'), { root: parent })).filter((marker) => !presets.configurePresets.has(basename(marker))).map((marker) => resolve(parent, marker.slice(0, marker.indexOf(owned))));
            yield* Effect.forEach(retired, (retiredTree) => Effect.andThen(NxRuntime.lock(join(retiredTree, owned, 'build.lock')), fs.remove(retiredTree, { recursive: true, force: true })), { discard: true });
            return { cwd, commandOptions, presets, folder };
        });
    }

    open(preset: string, build: readonly string[] = []) {
        const { workspaceRoot } = this;
        return Effect.gen({ self: this }, function* () {
            const { cwd, commandOptions, presets, folder } = yield* this.configure(preset);
            const { ninja, buildFile, projects, targets, fixes, ...configured } = yield* loadReply(workspaceRoot, cwd, folder, presets.configuration(build));
            const relativeToBuild = (output: string) => NxWorkspace.relativize(folder, resolve(folder, output));
            const analyzing = presets.tidy(preset).length > 0;
            const compiled = (analyzing ? yield* NxWorkspace.decodeFile(CompileCommands, join(folder, 'compile_commands.json')) : []).map(({ output }) => relativeToBuild(output));
            const directories = new Map(projects.map(({ root, directory }) => [root, directory] as const));
            const folders = new Map(projects.map(({ root, directory }) => [relativeToBuild(directory), root] as const));
            const artifacts = new Map(targets.flatMap(({ root, artifacts: files = [] }) => files.map(({ path }) => [relativeToBuild(path), root] as const)));
            const query = (...asked: readonly string[]) => Effect.map(runProcess(['ninja', '-C', folder, '-f', join(folder, buildFile), ...asked], commandOptions), Struct.get('stdout'));
            const pending = (units: readonly string[]) => Effect.map(query('-n', ...units), (stdout) => stepsOf(stdout).map(Struct.get('name')));
            const buildTogether = Effect.fnUntraced(function* <M extends { readonly root: string; readonly units: readonly string[] }>(command: readonly [string, ...string[]], members: readonly M[], report: (member: M, exit: Exit.Exit<string, Error>) => Effect.Effect<unknown>) {
                const parallel = NxWorkspace.parallel();
                const planned = yield* pending(Array.dedupe(members.flatMap(Struct.get('units'))));
                const total = tally(planned);
                const waiting = yield* Effect.forEach(planned.length === 0 ? [] : members, (member) => Effect.map(pending(member.units), (names) => ({ member, names })), { concurrency: parallel });
                const progress = yield* Ref.make({ tail: '', done: Record.empty<string, number>(), waiting });
                const observe = Effect.fnUntraced(function* (chunk: string) {
                    const state = yield* Ref.get(progress);
                    const parts = `${state.tail}${chunk}`.split(STEP);
                    const finished = parts.slice(0, -1).flatMap(stepsOf).filter(isFinished);
                    yield* print(finished.map(Struct.get('text')).join(''));
                    const done = Record.union(state.done, tally(finished.map(Struct.get('name'))), (a, b) => a + b);
                    const [complete, rest] = Array.partition(
                        state.waiting,
                        Filter.fromPredicate(({ names }) => names.length > 0 && names.every((name) => done[name] === total[name])),
                    );
                    yield* Ref.set(progress, { tail: parts.at(-1) ?? '', done, waiting: rest });
                    yield* Effect.forEach(complete, ({ member }) => report(member, Exit.succeed('')), { discard: true });
                });
                const buildExit = yield* runProcess(command, { ...commandOptions, stdout: observed(observe) }).pipe(
                    Effect.tap(({ stderr }) => print(stderr)),
                    Effect.catchTag('ProcessError', (error) =>
                        error.withOutput({
                            stdout: error.stdout
                                .split(STEP)
                                .filter((text) => !stepsOf(text).some(isFinished))
                                .join(''),
                        }),
                    ),
                    Effect.as(''),
                    Effect.exit,
                );
                const remaining = yield* Ref.get(progress);
                yield* print(stepsOf(remaining.tail).filter(isFinished).map(Struct.get('text')).join(''));
                const failures = Exit.match(buildExit, { onFailure: (cause) => cause.reasons.filter(Cause.isFailReason).map(Struct.get('error')).filter(Schema.is(ProcessError)), onSuccess: () => [] }).flatMap((error) =>
                    stepsOf(error.stdout).flatMap(({ text, failed }) => Array.fromNullishOr(failed[0]).map((output) => ({ error, text, failed, root: artifacts.get(relativeToBuild(output)) ?? findProjectForPath(relativeToBuild(output), folders) }))),
                );
                const batched = new Set<string | undefined>(members.map(Struct.get('root')));
                const unresolved = new Set(planned.length === 0 ? members : remaining.waiting.map(Struct.get('member')));
                const completed = failures.length === 0 ? buildExit : Exit.succeed('');
                const settle = Effect.fnUntraced(function* (member: M) {
                    const own = failures.filter(({ root }) => root === member.root);
                    const blocking =
                        own.length > 0
                            ? own
                            : yield* Effect.map(query('-t', 'inputs', ...member.units), (inputs) => {
                                  const reached = new Set([...member.units, ...inputs.split('\n')]);
                                  return failures.filter(({ failed }) => failed.some((output) => reached.has(output)));
                              });
                    return yield* Array.match(blocking, {
                        onEmpty: () => Effect.flatMap(pending(member.units), (left) => (left.length === 0 ? Effect.succeed('') : buildExit)),
                        onNonEmpty: (steps) => (steps.some(({ root }) => root !== member.root && batched.has(root)) ? Effect.interrupt : Effect.fail(Array.headNonEmpty(steps).error.withOutput({ stdout: steps.map(Struct.get('text')).join('') }))),
                    });
                });
                return yield* Effect.forEach(
                    members,
                    (member) =>
                        (failures.length > 0 && unresolved.has(member) ? settle(member) : completed).pipe(
                            Effect.exit,
                            Effect.map((exit) => ({ member, exit })),
                        ),
                    { concurrency: parallel },
                );
            });
            const targetsByRoot = Map.groupBy(targets, Struct.get('root'));
            return {
                commandOptions,
                ...configured,
                member: ({ name, data: { root } }: ProjectGraphProjectNode, { targets: selected, exclude = [] }: Pick<typeof CMakeTree.PresetStep.Type, 'targets' | 'exclude'> = {}) =>
                    Effect.map(
                        Effect.fromOption(Option.fromUndefinedOr(directories.get(root)), () => NxError.of({ _tag: 'Unsupported', expected: `a preset providing ${root}`, actual: preset }, name)),
                        (directory) => {
                            const own = (targetsByRoot.get(root) ?? []).filter((target) => !exclude.includes(target.name) && (selected === undefined || selected.includes(target.name)));
                            const objects = own.map((target) => `${posix.join(target.paths?.build ?? '.', 'CMakeFiles', target.name)}.dir/`);
                            const locations = Array.dedupe([directory, ...own.flatMap(({ paths }) => Array.fromNullishOr(paths?.build)).map((buildPath) => resolve(folder, buildPath))]);
                            return {
                                root,
                                directory,
                                units: analyzing ? compiled.filter((output) => objects.some((objectFolder) => output.startsWith(objectFolder))) : (selected ?? own.map(Struct.get('name'))),
                                benchmarks: own.flatMap(Struct.get('executables')),
                                fixesDirs: Array.dedupe(fixes.flatMap((fixesDir) => (isAbsolute(fixesDir) ? [fixesDir] : locations.map((location) => resolve(location, fixesDir))))),
                            };
                        },
                    ),
                build: <M extends { readonly root: string; readonly units: readonly string[] }>(args: readonly string[], members: readonly M[], forwarded: readonly string[] = [], report: (member: M, exit: Exit.Exit<string, Error>) => Effect.Effect<unknown> = () => Effect.void) => {
                    const command = ['cmake', '--build', ...args, '--target', ...Array.dedupe(members.flatMap(Struct.get('units'))), ...forwarded] as const;
                    const unread = Ref.makeUnsafe('');
                    const showSteps = Effect.fnUntraced(function* (chunk: string) {
                        const text = `${yield* Ref.get(unread)}${chunk}`;
                        const end = text.lastIndexOf('\n') + 1;
                        yield* Ref.set(unread, text.slice(end));
                        yield* print((text.slice(0, end).match(STATUS) ?? []).join(''));
                    });
                    const keepGoing = ninja ? [...(forwarded.includes('--') ? [] : ['--']), '-k', '0'] : [];
                    return ninja && members.length > 1
                        ? buildTogether([...command, ...keepGoing], members, report)
                        : runProcess([...command, ...keepGoing], { ...commandOptions, stdout: observed(showSteps) }).pipe(
                              Effect.map(({ stdout, stderr }) => stdout.replaceAll(STATUS, '') + stderr),
                              Effect.catchTag('ProcessError', (error) => error.withOutput({ stdout: error.stdout.replaceAll(STATUS, '') })),
                              Effect.exit,
                              Effect.map((exit) => members.map((member) => ({ member, exit }))),
                          );
                },
            };
        });
    }

    stage(project: ProjectGraphProjectNode, step: typeof CMakeTree.PresetStep.Type, flags: readonly string[]) {
        return Effect.gen({ self: this }, function* () {
            const fs = yield* FileSystem.FileSystem;
            const { values } = parseArgs({ args: [...flags], strict: false, options: { prefix: { type: 'string' } } });
            const { configure, build } = step;
            const { commandOptions, configuration, installPrefix, ...configured } = yield* this.open(configure, build);
            const member = yield* configured.member(project, step);
            const selected = String.isNonEmpty(configuration) ? ['--config', configuration] : [];
            yield* Effect.forEach(build === undefined || member.units.length === 0 ? [] : yield* configured.build([...build, ...selected], [member]), ({ exit }) => Effect.flatMap(exit, print), { discard: true });
            const prefix = resolve(commandOptions.cwd, Predicate.isString(values.prefix) ? values.prefix : yield* Effect.fromOption(installPrefix, () => NxError.of({ _tag: 'Missing', expected: 'CMAKE_INSTALL_PREFIX or --prefix' }, project.name)));
            const stage = yield* fs.makeTempDirectoryScoped();
            const windows = process.platform === 'win32';
            const staged = join(stage, windows ? 'payload' : prefix);
            yield* runProcess(['cmake', '--install', member.directory, ...selected, ...flags, ...(windows ? ['--prefix', staged] : [])], { ...commandOptions, env: { ...commandOptions.env, DESTDIR: windows ? '' : stage } }).pipe(Effect.tap(({ stdout, stderr }) => print(`${stdout}${stderr}`)));
            return { prefix, staged };
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BUILD]

const stepsOf = (output: string) => output.split(STEP).flatMap((text) => Array.fromNullishOr(/^\[\d+\/\d+\] (?<name>.*)/v.exec(text)?.groups?.['name']).map((name) => ({ name, text, failed: /^FAILED: (?:\[code=\d+\] )?(?<outputs>.*)$/mv.exec(text)?.groups?.['outputs']?.trim().split(' ') ?? [] })));
const isFinished = ({ failed }: ReturnType<typeof stepsOf>[number]) => failed.length === 0;
const print = (text: string) => (String.isEmpty(text.trim()) ? Effect.void : Console.log(text.trimEnd()));
const tally = (names: readonly string[]): Record.ReadonlyRecord<string, number> => Record.map(Array.groupBy(names, identity), Array.length);

const observed = (observe: (text: string) => Effect.Effect<void>) => {
    const decoder = new TextDecoder();
    return Sink.foldArray(
        () => new Uint8Array(),
        Function.constFalse,
        (_, chunks: Array.NonEmptyReadonlyArray<Uint8Array>) => pipe(Bytes.concat(chunks), (bytes) => Effect.as(observe(decoder.decode(bytes, { stream: true })), bytes)),
    );
};

const loadReply = Effect.fnUntraced(function* (workspaceRoot: string, cwd: string, folder: string, selected?: string) {
    const reply = join(folder, '.cmake/api/v1/reply');
    const read = <S extends Schema.Top>(schema: S, { jsonFile }: { readonly jsonFile: string }) => NxWorkspace.decodeFile(schema, join(reply, jsonFile));
    const jsonFile = yield* Effect.fromNullishOr((yield* NxWorkspace.listOptional(reply)).filter(String.startsWith('index-')).toSorted().at(-1));
    const kinds = yield* Effect.flatMap(read(Index, { jsonFile }), ({ reply: replies }) => Effect.fromNullishOr(replies[CLIENT]));
    const [{ paths, configurations }, { entries }] = yield* Effect.all([read(Codemodel, kinds['codemodel-v2']), read(CMakeCache, kinds['cache-v2'])], UNBOUNDED);
    const cache = new Map(entries.filter(({ value }) => value.length > 0).map(({ name, value }) => [name, value] as const));
    const model = configurations.find(({ name }) => name === (selected ?? cache.get('CMAKE_DEFAULT_BUILD_TYPE'))) ?? configurations[0];
    const projects = yield* Effect.forEach(model.projects, ({ directoryIndexes: [first] }) => Effect.map(Effect.fromNullishOr(model.directories[first]), (directory) => ({ root: NxWorkspace.relativize(workspaceRoot, resolve(cwd, directory.source)), directory: resolve(folder, directory.build) })));
    const targets = yield* Effect.forEach([...model.targets, ...(model.abstractTargets ?? [])], (listed) => Effect.zipWith(read(Target, listed), Effect.fromNullishOr(projects[listed.projectIndex]), (target, { root }) => ({ ...target, root })), UNBOUNDED);
    const byId = new Map(targets.map((target) => [target.id, target] as const));
    const linked = targets.flatMap((target) => [...(target.dependencies ?? []), ...(target.linkLibraries ?? []), ...(target.interfaceLinkLibraries ?? [])].flatMap(({ id = '' }) => Array.fromNullishOr(byId.get(id))).map((dependency) => [target, dependency] as const));
    const benchmarked = new Set(
        Traversal(targets, linked).reachable(
            targets.filter(({ name }) => CMakeTree.benchmarkTargets.has(name)),
            'incoming',
        ),
    );
    const generator = cache.get('CMAKE_GENERATOR') ?? '';
    return {
        ninja: generator.startsWith('Ninja'),
        buildFile: generator === 'Ninja Multi-Config' ? `build-${model.name}.ninja` : 'build.ninja',
        configuration: model.name,
        installPrefix: Option.fromUndefinedOr(cache.get('CMAKE_INSTALL_PREFIX')),
        projects,
        targets: targets.filter(({ abstract, imported }) => abstract !== true && imported !== true).map((target) => ({ ...target, executables: target.type === 'EXECUTABLE' && benchmarked.has(target) ? (target.artifacts ?? []).map(({ path }) => resolve(paths.build, path)) : [] })),
        fixes: Array.dedupe(LANGUAGES.flatMap((language) => Array.fromNullishOr(cache.get(`CMAKE_${language}_CLANG_TIDY_EXPORT_FIXES_DIR`)))),
    };
});

// --- [VCPKG]

const dependencyNames = (dependencies: typeof Dependencies.Type = []) => dependencies.map((dependency) => (Predicate.isString(dependency) ? dependency : dependency.name));

const readManifests = Effect.fnUntraced(function* (manifest: string) {
    const entries = yield* Effect.forEach(MANIFESTS, (name) => NxWorkspace.decodeOptionalFile(Registries, join(manifest, name)).pipe(Effect.map(Option.map((document) => ({ file: join(manifest, name), document })))), UNBOUNDED);
    return Array.getSomes(entries);
});

const overlayPorts = Effect.fnUntraced(function* (directory: string) {
    const entries = yield* NxWorkspace.listOptional(directory);
    const folders = entries.includes('vcpkg.json') || entries.includes('CONTROL') ? [directory] : entries.map((entry) => join(directory, entry)).filter((path) => statSync(path, { throwIfNoEntry: false })?.isDirectory());
    const ports = yield* Effect.forEach(
        folders,
        Effect.fnUntraced(function* (root) {
            const manifest = join(root, 'vcpkg.json');
            const control = join(root, 'CONTROL');
            const document = Option.map(yield* NxWorkspace.decodeOptionalFile(Port, manifest), ({ name, dependencies }) => ({ root, manifest, name, dependencies: dependencyNames(dependencies) }));
            return Option.isSome(document) ? document : Option.map(yield* NxWorkspace.readOptional(control), (text) => ({ root, manifest: control, name: /^source:[\t ]*(?<name>\S+)/imv.exec(text)?.groups?.['name'] ?? basename(root), dependencies: Array.empty<string>() }));
        }),
        UNBOUNDED,
    );
    return Array.getSomes(ports);
});

// --- [PRESETS]

const byType = Match.discriminator('type');
const decodeJobs = Schema.decodeUnknownOption(Jobs);
const decodePools = Schema.String.pipe(Schema.decodeTo(Schema.Record(Schema.String, Jobs), SchemaTransformation.splitKeyValue({ separator: ';' })), Schema.decodeEffect);
const presetEnvironment = (entries: readonly PresetEntry[]) => Record.fromEntries(entries.toReversed().flatMap(({ preset: { environment = {} } }) => Record.toEntries(environment)));

const collectStrings = (value: unknown): readonly string[] =>
    Match.value(value).pipe(
        Match.when(Predicate.isString, (text): readonly string[] => [text]),
        Match.when(Predicate.isObjectOrArray, (object) => Object.values(object).flatMap(collectStrings)),
        Match.orElse(Array.empty<string>),
    );

const externalEnv = (value: unknown, own: ReadonlySet<string> = new Set()) => {
    const refs = collectStrings(value).flatMap((text) => text.matchAll(MACRO).toArray());
    return Array.dedupe(refs.flatMap(([, kind, name = '']) => (kind === 'penv' || (kind === 'env' && !own.has(name)) ? [name] : [])));
};

const presetLineage = (byName: ReadonlyMap<string, PresetEntry>, name: string, visited: ReadonlySet<string> = new Set()): readonly PresetEntry[] => {
    const entry = byName.get(name);
    return entry === undefined || visited.has(name) ? [] : [entry, ...Array.ensure(entry.preset.inherits ?? []).flatMap((parent) => presetLineage(byName, parent, new Set(visited).add(name)))];
};

const evaluateCondition = (condition: Condition, expand: (text: string) => string): boolean =>
    Match.value(condition).pipe(
        Match.when(Predicate.isBoolean, (flag) => flag),
        byType('const', ({ value }) => value),
        byType('equals', 'notEquals', ({ type: op, lhs, rhs }) => (expand(lhs) === expand(rhs)) !== (op === 'notEquals')),
        byType('inList', 'notInList', ({ type: op, string, list }) => list.map(expand).includes(expand(string)) !== (op === 'notInList')),
        byType('matches', 'notMatches', ({ type: op, string, regex }) => new RegExp(expand(regex), 'u').test(expand(string)) !== (op === 'notMatches')),
        byType('anyOf', 'allOf', ({ type: op, conditions }) => conditions[op === 'anyOf' ? 'some' : 'every']((c) => evaluateCondition(c, expand))),
        byType('not', ({ condition: inner }) => !evaluateCondition(inner, expand)),
        Match.exhaustive,
    );

const readPresets = Effect.fnUntraced(function* (workspaceRoot: string, tree: string, variables: Record.ReadonlyRecord<string, string | undefined>) {
    const sourceDir = join(workspaceRoot, tree);
    const buildLevel = Option.getOrUndefined(decodeJobs(variables['CMAKE_BUILD_PARALLEL_LEVEL']));
    const hostSystemName = type().replace(/^Windows_NT$/v, 'Windows');
    const baseMacros = (fileDir: string): Record.ReadonlyRecord<string, string> => ({ sourceDir, sourceParentDir: dirname(sourceDir), sourceDirName: basename(sourceDir), fileDir, hostSystemName, pathListSep: delimiter, dollar: '$' });
    const expandMacros = (text: string, macros: Record.ReadonlyRecord<string, string>, environment: Record.ReadonlyRecord<string, string | null> = {}, expandedKeys: ReadonlySet<string> = new Set()): string => {
        const sources: Record.ReadonlyRecord<string, (key: string) => string | undefined> = {
            '': (key) => macros[key],
            penv: (key) => variables[key] ?? '',
            env: (key) => {
                const own = expandedKeys.has(key) ? null : environment[key];
                return own === undefined ? (variables[key] ?? '') : expandMacros(own ?? '', macros, environment, new Set(expandedKeys).add(key));
            },
        };
        return text.replaceAll(MACRO, (macro, namespace: string | undefined, key: string) => sources[namespace ?? '']?.(key) ?? macro);
    };
    const follow = (file: string, stack: ReadonlySet<string> = new Set()): Effect.Effect<readonly (readonly [string, typeof Presets.Type])[], PlatformError.PlatformError | NxError, FileSystem.FileSystem> =>
        stack.has(file)
            ? Effect.fail(NxError.of({ _tag: 'Refused', detail: 'Cyclic include among presets files', findings: [file, ...stack] }, file))
            : Effect.gen(function* () {
                  const doc = yield* NxWorkspace.decodeFile(Presets, file, { root: workspaceRoot });
                  const folder = join(workspaceRoot, posix.dirname(file));
                  const next = new Set(stack).add(file);
                  const macros = baseMacros(folder);
                  const nested = yield* Effect.forEach(doc.include ?? [], (include) => follow(NxWorkspace.relativize(workspaceRoot, resolve(folder, expandMacros(include, macros))), next), UNBOUNDED);
                  return [[file, doc] as const, ...nested.flat()];
              });
    const user = posix.join(tree, 'CMakeUserPresets.json');
    const read = Record.fromEntries([...(yield* follow(posix.join(tree, CMakeLists.presetsFile))), ...(yield* follow(user).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed([]))))]);
    const presetFiles = Array.dedupe([user, ...Record.keys(read)]);
    const indexKind = (kind: Step) => {
        const entries = new Map(Record.toEntries(read).flatMap(([file, doc]) => (doc[`${kind}Presets`] ?? []).map((preset) => [preset.name, { preset, fileDir: join(workspaceRoot, posix.dirname(file)) }] as const)));
        return new Map(entries.keys().map((name) => [name, Array.dedupe(presetLineage(entries, name))] as const));
    };
    const kinds = { configure: indexKind('configure'), build: indexKind('build'), test: indexKind('test'), package: indexKind('package') };
    const lineage = (kind: Step, name: string) => kinds[kind].get(name) ?? [];
    const originOf = <K extends keyof typeof Preset.Type>(kind: Step, name: string, key: K) => lineage(kind, name).find(({ preset }) => preset[key] !== undefined);
    const presetField = <K extends keyof typeof Preset.Type>(kind: Step, name: string, key: K) => originOf(kind, name, key)?.preset[key];
    const mergedEnv = (kind: Step, name: string) => {
        const configure = presetField(kind, name, 'configurePreset');
        const [self, ...parents] = lineage(kind, name);
        const inherit = configure !== undefined && presetField(kind, name, 'inheritConfigureEnvironment') !== false;
        return { ...presetEnvironment(parents), ...(inherit && presetEnvironment(lineage('configure', configure))), ...self?.preset.environment };
    };
    const expandFor = (kind: Step, name: string, system: string = hostSystemName) => {
        const configurePresetName = kind === 'configure' ? name : (presetField(kind, name, 'configurePreset') ?? '');
        const generator = presetField('configure', configurePresetName, 'generator') ?? '';
        const environment = mergedEnv(kind, name);
        return (text: string, origin?: PresetEntry) => expandMacros(text, { ...baseMacros(origin?.fileDir ?? sourceDir), presetName: name, configurePresetName, generator, hostSystemName: system }, environment);
    };
    const visible = (kind: Step, name: string, system?: string): boolean => {
        const origin = originOf(kind, name, 'condition');
        const condition = origin?.preset.condition;
        const expand = expandFor(kind, name, system);
        const configure = presetField(kind, name, 'configurePreset');
        return (
            lineage(kind, name)[0]?.preset.hidden !== true &&
            (condition === null || condition === undefined || (!collectStrings(condition).some((text) => text.includes('$vendor{')) && evaluateCondition(condition, (text) => expand(text, origin)))) &&
            (kind === 'configure' || (configure !== undefined && visible('configure', configure, system)))
        );
    };
    const effective = new Map(
        kinds.configure.entries().map(([name, entries]) => {
            const expand = expandFor(
                'configure',
                name,
                [hostSystemName, ...Record.values(HOSTS)].find((system) => visible('configure', name, system)),
            );
            const field = (key: 'binaryDir' | 'toolchainFile' | 'installDir') => expand(presetField('configure', name, key) ?? '', originOf('configure', name, key));
            const binary = resolve(sourceDir, field('binaryDir'));
            const raw = Record.fromEntries(entries.toReversed().flatMap((entry) => Record.collect(entry.preset.cacheVariables ?? {}, (key, value) => [key, { entry, value }] as const)));
            const cache = Record.filter(
                Record.map(raw, ({ value, entry }) => {
                    const item = Predicate.isObject(value) ? value.value : value;
                    return Predicate.isString(item) ? expand(item, entry) : item?.toString().toUpperCase();
                }),
                Predicate.isString,
            );
            const environment = Record.map(mergedEnv('configure', name), (text) => (text === null ? undefined : expand(text)));
            const env = (key: string) => (Record.has(environment, key) ? environment[key] : variables[key]);
            const files = [[field('toolchainFile'), cache['CMAKE_TOOLCHAIN_FILE'], env('CMAKE_TOOLCHAIN_FILE')].find(Boolean), cache['VCPKG_CHAINLOAD_TOOLCHAIN_FILE']].filter(Predicate.isString).map((toolchain) => [resolve(binary, toolchain), resolve(sourceDir, toolchain)] as const);
            return [name, { binary, cache, env, environment, files, generator: presetField('configure', name, 'generator') ?? env('CMAKE_GENERATOR'), install: field('installDir') }] as const;
        }),
    );
    const cacheVariable = (name: string, key: string) => effective.get(name)?.cache[key];
    const cacheList = (name: string, key: string) => (cacheVariable(name, key) ?? '').split(';').filter(String.isNonEmpty);
    const binaryDir = (name: string) => effective.get(name)?.binary ?? sourceDir;
    const manifestsByDir = yield* Cache.make({ capacity: Number.POSITIVE_INFINITY, lookup: readManifests });
    const overlays = yield* Cache.make({ capacity: Number.POSITIVE_INFINITY, lookup: overlayPorts });
    const includes = yield* Cache.make({
        capacity: Number.POSITIVE_INFINITY,
        lookup: (file: string) =>
            Effect.sync(() => {
                const toolchain = NxWorkspace.relativize(workspaceRoot, file);
                return [toolchain, ...CMakeLists.read(workspaceRoot, toolchain).files];
            }),
    });
    const vcpkg = Effect.fnUntraced(function* (name: string) {
        const { files = [], env = (key: string) => variables[key], binary = sourceDir } = effective.get(name) ?? {};
        const directory = resolve(sourceDir, cacheVariable(name, 'VCPKG_MANIFEST_DIR') ?? '.');
        const manifests = yield* Cache.get(manifestsByDir, directory);
        const declared = manifests.flatMap(({ document }) => [document.configuration, document['vcpkg-configuration'], document]).filter(Predicate.isNotUndefined);
        const options = cacheList(name, 'VCPKG_INSTALL_OPTIONS');
        const overlay = Record.map(OVERLAYS, (keyName, key) => {
            const flag = `--${key}=`;
            const pathsFromArgs = [...cacheList(name, keyName), ...options.filter(String.startsWith(flag)).map((arg) => arg.slice(flag.length))];
            const paths = (entries: readonly string[]) => entries.filter(String.isNonEmpty).map((entry) => resolve(sourceDir, entry));
            return Array.dedupe([...paths(pathsFromArgs), ...declared.flatMap((registry) => (registry[key] ?? []).map((entry) => resolve(directory, entry))), ...paths((env(keyName) ?? '').split(delimiter))]);
        });
        const staged = options.flatMap((option) => Array.fromNullishOr(/^--x-(?:buildtrees|packages)-root=(?<dir>.+)$/v.exec(option)?.groups?.['dir']));
        const defaults = !/^(?:1|on|true|y|yes)$/iv.test(cacheVariable(name, 'VCPKG_MANIFEST_NO_DEFAULT_FEATURES') ?? '');
        const direct = manifests.flatMap(({ document }) => [...dependencyNames(document.dependencies), ...[...cacheList(name, 'VCPKG_MANIFEST_FEATURES'), ...(defaults ? (document['default-features'] ?? []) : [])].flatMap((feature) => dependencyNames(document.features?.[feature]?.dependencies))]);
        const triplets = ['VCPKG_TARGET_TRIPLET', 'VCPKG_HOST_TRIPLET'].flatMap((key) => cacheList(name, key)).flatMap((triplet) => overlay['overlay-triplets'].map((folder) => join(folder, `${triplet}.cmake`)));
        const availablePorts = (yield* Effect.forEach(overlay['overlay-ports'], (folder) => Cache.get(overlays, folder), UNBOUNDED)).flat();
        const portsByName = new Map(availablePorts.toReversed().map((port) => [port.name, port] as const));
        const relative = (path: string) => NxWorkspace.relativize(workspaceRoot, resolve(sourceDir, path));
        const installed = relative(cacheVariable(name, 'VCPKG_INSTALLED_DIR') ?? join(binary, 'vcpkg_installed'));
        const selected = files.map(([candidate, fallback]) => (statSync(candidate, { throwIfNoEntry: false })?.isFile() === true ? candidate : fallback));
        const toolchains = Array.dedupe((yield* Effect.forEach([...selected, ...triplets], (toolchain) => Cache.get(includes, toolchain), UNBOUNDED)).flat());
        return {
            installed,
            manifests: manifests.map(({ file }) => relative(file)),
            overlays: overlay['overlay-ports'].map(relative).filter(NxWorkspace.isContained),
            caches: [...(manifests.length === 0 ? [] : [installed]), ...staged.map(relative)],
            toolchains,
            sources: [...MANIFESTS.map((file) => relative(join(directory, file))), ...toolchains],
            platforms: Record.fromEntries(
                manifests
                    .flatMap(({ document }) => [document, ...Record.values(document.features ?? {})])
                    .flatMap(({ dependencies = [] }) => dependencies.flatMap((dependency) => (Predicate.isString(dependency) || dependency.platform === undefined ? [] : [[dependency.name, dependency.platform.match(/[!&\(\),\|]|[^\s!&\(\),\|]+/gv) ?? []] as const]))),
            ),
            selected: Traversal.from(direct, (port) => portsByName.get(port)?.dependencies ?? []),
            ports: [...portsByName.values()].map((port) => ({ ...port, root: relative(port.root), manifest: relative(port.manifest) })).filter(({ root }) => NxWorkspace.isWorkspacePath(root)),
        };
    });
    return {
        inputs: [...presetFiles.filter(NxWorkspace.isContained).map((file) => ({ fileset: NxWorkspace.fileset(file), includeIgnored: true })), ...IDENTITY.map((env) => ({ env })), { runtime: 'cmake --version' }],
        installed: Array.dedupe([...presetFiles.map((file) => join(workspaceRoot, file)), ...effective.values().flatMap(({ files }) => files.map(([candidate]) => candidate))]),
        workflows: (system: keyof typeof HOSTS) => {
            const configures = [...kinds.configure.keys()].filter((name) => visible('configure', name, HOSTS[system]));
            const defaultsFor = (kind: Exclude<Step, 'configure'>) => {
                const names = [...kinds[kind].keys()].filter((name) => visible(kind, name, HOSTS[system]));
                return new Map(names.toReversed().map((name) => [presetField(kind, name, 'configurePreset'), name] as const));
            };
            const defaultsByPreset = { build: defaultsFor('build'), test: defaultsFor('test'), package: defaultsFor('package') };
            const impliedWorkflow = (configure: string) => ({ name: configure, configure, build: defaultsByPreset.build.get(configure), test: defaultsByPreset.test.get(configure), package: defaultsByPreset.package.get(configure) });
            const workflows = Record.values(read)
                .flatMap(({ workflowPresets = [] }) => workflowPresets)
                .filter(({ steps }) => steps[0].type === 'configure' && steps.every(({ type: kind, name }) => kinds[kind].has(name) && visible(kind, name, HOSTS[system])))
                .map(({ name, steps }) => {
                    const plain = impliedWorkflow(steps[0].name);
                    const pick = (kind: Exclude<Step, 'configure'>) => steps.find((each) => each.type === kind)?.name ?? plain[kind];
                    return { ...plain, name: kinds.configure.has(name) && name !== plain.configure ? `workflow-${name}` : name, build: pick('build'), test: pick('test'), package: pick('package') };
                });
            return [...configures.map((configure) => workflows.find(({ name }) => name === configure) ?? impliedWorkflow(configure)), ...workflows.filter(({ name, configure }) => name !== configure)];
        },
        platforms: Struct.keys(HOSTS).filter((platform) => kinds.configure.keys().some((name) => visible('configure', name, HOSTS[platform]))),
        binaryDir,
        generator: (name: string) => effective.get(name)?.generator,
        configurePresets: kinds.configure,
        cacheVariable,
        outputs: (name: string, types: readonly string[] = ['ARCHIVE', 'LIBRARY', 'RUNTIME']) => Array.dedupe(types.flatMap((kind) => Array.fromNullishOr(cacheVariable(name, `CMAKE_${kind}_OUTPUT_DIRECTORY`)))).map((directory) => NxWorkspace.relativize(workspaceRoot, resolve(binaryDir(name), directory))),
        compileJobs: (name: string) => decodePools(cacheVariable(name, 'CMAKE_JOB_POOLS') ?? '').pipe(Effect.mapBoth({ onSuccess: (pools) => pools[cacheVariable(name, 'CMAKE_JOB_POOL_COMPILE') ?? ''], onFailure: NxError.undecodable(`CMAKE_JOB_POOLS of configure preset ${name}`) })),
        vcpkg,
        configuration: ([, preset = '']: readonly string[]) => presetField('build', preset, 'configuration'),
        tidy: (name: string) =>
            LANGUAGES.flatMap((language) =>
                Array.fromNullishOr(cacheVariable(name, `CMAKE_${language}_CLANG_TIDY`))
                    .filter(String.isNonEmpty)
                    .map((launcher) => {
                        const tokens = launcher.split(';');
                        const leading = Array.takeWhile(tokens, (word) => !word.startsWith('-'));
                        const unwrapped = Array.dropWhile(leading, (word) => TIDY_WRAPPERS.has(basename(word, '.exe').toLowerCase()));
                        const { 'config-file': file } = parseArgs({ args: launcher.replaceAll(/(?<=^|;)-(?!-)/gv, '--').split(';'), options: { 'config-file': { type: 'string' } }, strict: false, allowPositionals: true }).values;
                        return {
                            tool: Array.isReadonlyArrayNonEmpty(unwrapped) ? unwrapped : leading,
                            config: Predicate.isString(file) ? NxWorkspace.relativize(workspaceRoot, resolve(binaryDir(name), file)) : undefined,
                            fixes: String.isNonEmpty(cacheVariable(name, `CMAKE_${language}_CLANG_TIDY_EXPORT_FIXES_DIR`) ?? ''),
                        };
                    }),
            ),
        caches: (name: string) => VCPKG_CACHES.map((key) => effective.get(name)?.env(key) ?? '').filter(String.isNonEmpty),
        settingsHash: (name: string, files: readonly string[], args: readonly string[]) => {
            const { cache, env, environment, install } = effective.get(name) ?? {};
            return hashObject([sourceDir, name, ...args, (['generator', 'architecture', 'toolset'] as const).map((key) => presetField('configure', name, key)), cache, environment, install, [...IDENTITY, ...INITIAL].map((key) => env?.(key)), files.map((file) => hashFile(join(workspaceRoot, file)))]);
        },
        buildJobs: (name = '') => buildLevel ?? Array.fromNullishOr(presetField('build', name, 'jobs')).find((jobs) => jobs > 0),
        testJobs: (name: string) => {
            const jobs = lineage('test', name).find(({ preset }) => preset.execution?.jobs !== undefined)?.preset.execution?.jobs ?? 1;
            return jobs === '' || jobs === 0 ? undefined : jobs;
        },
        environmentInputs: (kind: Step, name: string) => {
            const environment = mergedEnv(kind, name);
            return externalEnv(environment, new Set(Record.keys(Record.filter(environment, Predicate.isString)))).map((env) => ({ env }));
        },
        environment: Array.dedupe([
            ...externalEnv(
                Record.values(read).flatMap(({ include = [], configurePresets = [], buildPresets = [], testPresets = [], packagePresets = [] }) => [
                    include,
                    configurePresets.map(Struct.pick(['binaryDir', 'toolchainFile', 'cacheVariables', 'environment', 'condition'])),
                    [...buildPresets, ...testPresets, ...packagePresets].map(({ condition }) => condition),
                ]),
            ),
            ...Record.values(OVERLAYS),
            'CMAKE_BUILD_PARALLEL_LEVEL',
            'CMAKE_TOOLCHAIN_FILE',
        ]),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { CMakeTree };
