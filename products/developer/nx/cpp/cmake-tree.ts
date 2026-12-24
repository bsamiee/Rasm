import { existsSync, statSync } from 'node:fs';
import { availableParallelism, type } from 'node:os';
import { basename, delimiter, dirname, isAbsolute, join, matchesGlob, posix, resolve } from 'node:path';
import process from 'node:process';
import { parseArgs } from 'node:util';
import type { ProjectGraphProjectNode } from '@nx/devkit';
import { FileLock, findProjectForPath, hashFile, hashObject } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { Reach } from '@rasm/nx/reach';
import { Runtime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { ExitError } from '@rasm/process/errors';
import { Array, Bytes, Cache, Cause, Data, Effect, Exit, FileSystem, Filter, Function, identity, Match, Option, PathFilter, type PlatformError, Predicate, Record, Ref, Schema, Sink, String, Struct } from 'effect';
import { CMakeLists } from '#/cmake-lists';

// --- [VALUES] --------------------------------------------------------------------------

const CLIENT = `client-${basename(NxWorkspace.readPackageManifest(import.meta.url).name)}`;
const UNBOUNDED = { concurrency: 'unbounded' } as const;
const STEPS = ['configure', 'build', 'test', 'package'] as const;
const MACRO = /\$(?<ns>p?env|vendor)?\{(?<name>[^\}]+)\}/gv;
const OVERLAYS = { 'overlay-ports': 'VCPKG_OVERLAY_PORTS', 'overlay-triplets': 'VCPKG_OVERLAY_TRIPLETS' } as const;
const HOSTS = { darwin: 'Darwin', linux: 'Linux', win32: 'Windows' } as const;
const VCPKG_CACHES = ['VCPKG_DEFAULT_BINARY_CACHE', 'VCPKG_DOWNLOADS', 'X_VCPKG_REGISTRIES_CACHE'] as const;
const CACHE_ENVIRONMENT = new Set<string>([...VCPKG_CACHES, 'VCPKG_BINARY_SOURCES', 'XDG_CACHE_HOME', 'CTCACHE_DIR', 'CTCACHE_STATS_DIR', 'TOOLCHAIN_LTO_CACHE_DIR', 'SCCACHE_DIR', 'SCCACHE_CONF', 'SCCACHE_SERVER_UDS', 'SCCACHE_BASEDIRS', 'SCCACHE_BASEDIRS_GIT_ROOT', 'SCCACHE_IGNORE_SERVER_IO_ERROR']);
const TIDY_WRAPPERS = new Set(['clang-tidy-cache', 'ctcache']);
const LANGUAGES = ['C', 'CXX', 'OBJC', 'OBJCXX'] as const;
const COMPILERS = LANGUAGES.flatMap((language) => [language === 'C' ? 'CC' : language, `${language}FLAGS`]);
const ABI = ['VCPKG_ABI_ENVIRONMENT_ID', 'SDKROOT', 'DEVELOPER_DIR', 'TOOLCHAINS', 'MACOSX_DEPLOYMENT_TARGET', 'LINUX_MULTIARCH_ROOT', 'LDFLAGS', 'CMAKE_GENERATOR', 'CMAKE_GENERATOR_PLATFORM', 'CMAKE_GENERATOR_TOOLSET', 'CMAKE_TOOLCHAIN_FILE'];
const STEP = /(?=^\[\d+\/\d+\] )/mv;
const BENCHMARK_TARGETS = new Set(['benchmark::benchmark', 'benchmark::benchmark_main']);

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ALIASES]

type Step = (typeof STEPS)[number];
type Condition = typeof Comparison.Type | { readonly type: 'anyOf' | 'allOf'; readonly conditions: readonly Condition[] } | { readonly type: 'not'; readonly condition: Condition };
type PresetEntry = { readonly preset: typeof Preset.Type; readonly fileDir: string; readonly version: number };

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
    version: Schema.optionalKey(Schema.Int),
    include: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    ...Struct.Record(['configurePresets', 'buildPresets', 'testPresets', 'packagePresets'], Preset.pipe(Schema.Array, Schema.optionalKey)),
    workflowPresets: Schema.Struct({ name: Schema.String, steps: Schema.NonEmptyArray(Schema.Struct({ type: Schema.Literals(STEPS), name: Schema.String })) }).pipe(Schema.Array, Schema.optionalKey),
}).pipe(Schema.fromJsonString);

const TargetRef = Schema.Struct({ jsonFile: Schema.String, projectIndex: Schema.Int });
const Codemodel = Schema.Struct({
    paths: Schema.Struct(Struct.Record(['source', 'build'], Schema.String)),
    configurations: Schema.NonEmptyArray(
        Schema.Struct({
            name: Schema.String,
            directories: Schema.Array(Schema.Struct({ ...Struct.Record(['source', 'build', 'jsonFile'], Schema.String), childIndexes: Schema.Int.pipe(Schema.Array, Schema.optionalKey) })),
            projects: Schema.Array(Schema.Struct({ directoryIndexes: Schema.NonEmptyArray(Schema.Int) })),
            targets: Schema.Array(TargetRef),
            abstractTargets: TargetRef.pipe(Schema.Array, Schema.optionalKey),
        }),
    ),
}).pipe(Schema.fromJsonString);
const Directory = Schema.Struct({ installers: Schema.Array(Schema.Struct({ ...Struct.Record(['type', 'component'], Schema.String), isExcludeFromAll: optBool, paths: Schema.Union([Schema.String, Schema.Struct({ from: Schema.String })]).pipe(Schema.Array, Schema.optionalKey) })) }).pipe(Schema.fromJsonString);
const Target = Schema.Struct({
    ...Struct.Record(['id', 'name'], Schema.String),
    type: optStr,
    ...Struct.Record(['abstract', 'imported'], optBool),
    paths: Schema.optionalKey(Schema.Struct({ build: Schema.String })),
    artifacts: Schema.Struct({ path: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
    compileGroups: Schema.Struct({ language: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
    ...Struct.Record(['linkLibraries', 'interfaceLinkLibraries', 'dependencies'], Schema.Struct({ id: optStr }).pipe(Schema.Array, Schema.optionalKey)),
}).pipe(Schema.fromJsonString);
const Toolchains = Schema.fromJsonString(Schema.Struct({ toolchains: Schema.Array(Schema.Struct({ language: Schema.String })) }));
const CMakeCache = Schema.fromJsonString(Schema.Struct({ entries: Schema.Array(Schema.Struct(Struct.Record(['name', 'value'], Schema.String))) }));
const Queries = { 'codemodel-v2': Codemodel, 'toolchains-v1': Toolchains, 'cache-v2': CMakeCache };
const Index = Schema.fromJsonString(Schema.Struct({ reply: Schema.Struct({ [CLIENT]: Schema.Struct(Struct.Record(Struct.keys(Queries), Schema.Struct({ jsonFile: Schema.String }))).pipe(Schema.optionalKey) }) }));
const Overlays = Schema.Struct(Record.map(OVERLAYS, () => Schema.String.pipe(Schema.Array, Schema.optionalKey)));
const Dependencies = Schema.Union([Schema.String, Schema.Struct({ name: Schema.String, platform: optStr })]).pipe(Schema.Array, Schema.optionalKey);
const Registries = Schema.Struct({
    ...Overlays.fields,
    ...Struct.Record(['configuration', 'vcpkg-configuration'], Schema.optionalKey(Overlays)),
    dependencies: Dependencies,
    'default-features': Schema.Array(Schema.String).pipe(Schema.optionalKey),
    features: Schema.Record(Schema.String, Schema.Struct({ dependencies: Dependencies })).pipe(Schema.optionalKey),
}).pipe(Schema.fromJsonString);
const Commands = Schema.Struct({ output: Schema.String }).pipe(Schema.Array, Schema.fromJsonString);
const Port = Schema.fromJsonString(Schema.Struct({ name: Schema.String, dependencies: Dependencies }));

// --- [CONFIGURATION]

class CMakeTree extends Data.Class<{ readonly workspaceRoot: string; readonly tree: string; readonly environment?: Record.ReadonlyRecord<string, string> }> {
    static readonly identity = ['CMAKE_SYSTEM_ENVIRONMENT_ID', ...ABI, ...COMPILERS];
    static readonly PresetStep = Schema.Struct({ configure: Schema.String.annotate({ description: 'Configure preset run first' }), build: Schema.Array(Schema.String).check(Schema.isMinLength(1)).pipe(Schema.optionalKey).annotate({ description: 'cmake --build preset or folder for the targets of the project' }) });

    get presets() {
        return readPresets(this.workspaceRoot, this.tree, { ...process.env, ...this.environment });
    }

    configure(preset: string, requested?: readonly string[], build: readonly string[] = []) {
        const { workspaceRoot, tree } = this;
        const cwd = join(workspaceRoot, tree);
        const shell = { cwd, env: { NINJA_STATUS: '[%f/%t] ', ...this.environment } };
        return Effect.gen({ self: this }, function* () {
            const configuration = yield* readPresets(workspaceRoot, tree, { ...process.env, ...this.environment }, requested);
            const fs = yield* FileSystem.FileSystem;
            const folder = configuration.binaryDir(preset);
            const storage = join(folder, '.cmake', CLIENT);
            const marker = (client: string) => join(client, 'basis');
            const readBasis = (client: string) =>
                NxWorkspace.read(marker(client)).pipe(
                    Effect.map((contents) => {
                        const [origin, name, abi, settings, ...keys] = Option.getOrElse(contents, () => '').split('\n');
                        return { origin, name, abi, settings, keys };
                    }),
                );
            const layout = yield* configuration.ports(preset);
            const basis = configuration.basis(preset, layout.toolchains);
            const locks = [join(storage, 'build.lock'), ...(layout.manifests.length === 0 ? [] : [`${resolve(workspaceRoot, layout.installed)}.lock`])];
            yield* Effect.forEach(locks.toSorted(), Runtime.hold, { discard: true });
            yield* Effect.forEach(basis.caches, (directory) => fs.makeDirectory(resolve(cwd, directory), { recursive: true }), { ...UNBOUNDED, discard: true });
            const { abi, settings, keys } = yield* readBasis(storage);
            const removed = Array.difference(Array.dedupe([...keys, ...(settings === basis.settings ? [] : basis.initialized)]), basis.keys);
            const selected = configuration.configuration(build);
            const lookup = (state: Effect.Success<ReturnType<typeof locate>>) => loadReply(workspaceRoot, cwd, state, selected);
            const previous = locate(folder).pipe(
                Effect.flatMap(lookup),
                Effect.tap(({ ninja, vcpkg }) => {
                    const files = [join(folder, 'CMakeCache.txt'), ...Option.toArray(ninja).map(() => join(folder, 'build.ninja')), ...Option.toArray(vcpkg).map(Struct.get('installed'))];
                    return Effect.forEach(files, (at) => fs.access(at), { discard: true });
                }),
            );
            const compatible = abi === basis.abi ? yield* Effect.option(previous) : Option.none();
            const analyzing = configuration.tidy(preset).length > 0;
            const fresh = Option.isNone(compatible) && requested?.includes('--fresh') !== true;
            const attempt = yield* fs.makeTempDirectory({ directory: storage, prefix: 'attempt-' });
            const stream = Effect.fnUntraced(function* (channel: 'stdout' | 'stderr') {
                const file = yield* fs.open(join(attempt, `${channel}.log`), { flag: 'w' });
                const decoder = new TextDecoder();
                return (observe: (text: string) => Effect.Effect<void> = () => Effect.void) =>
                    Sink.foldArray(
                        () => new Uint8Array(),
                        Function.constFalse,
                        (_, chunks: Array.NonEmptyReadonlyArray<Uint8Array>) => {
                            const bytes = Bytes.concat(chunks);
                            process[channel].write(bytes);
                            return file.writeAll(bytes).pipe(Effect.andThen(observe(decoder.decode(bytes, { stream: true }))), Effect.as(bytes));
                        },
                    );
            });
            const outputStream = yield* stream('stdout');
            const live = { ...shell, stdout: outputStream(), stderr: (yield* stream('stderr'))() };
            yield* compatible.pipe(
                Option.filter(() => requested === undefined && settings === basis.settings),
                Option.flatMap(Struct.get('ninja')),
                Option.match({
                    onSome: (program) => run([program, '-C', folder, 'build.ninja'], live),
                    onNone: Effect.fnUntraced(function* () {
                        const queryDir = join(folder, '.cmake/api/v1/query', CLIENT);
                        yield* fs.makeDirectory(queryDir, { recursive: true });
                        yield* Effect.forEach(Struct.keys(Queries), (kind) => fs.writeFileString(join(queryDir, kind), ''), { ...UNBOUNDED, discard: true });
                        yield* run(['cmake', '--preset', preset, ...(fresh ? ['--fresh'] : removed.map((key) => `-U${key}`)), ...(analyzing ? ['-DCMAKE_EXPORT_COMPILE_COMMANDS=ON'] : []), ...(requested ?? [])], live);
                    }),
                }),
            );
            const state = yield* locate(folder);
            const configured = yield* compatible.pipe(
                Option.filter(({ index }) => index === state.index),
                Option.match({
                    onSome: Effect.succeed,
                    onNone: Effect.fnUntraced(function* () {
                        const reply = yield* lookup(state);
                        yield* reply.ninja.pipe(
                            Option.map((program) => run([program, '-C', folder, '-t', 'cleandead'], shell)),
                            Effect.transposeOption,
                        );
                        const parent = dirname(folder);
                        const owner = (at: string) => hashObject([cwd, at]);
                        yield* fs.writeFileString(marker(storage), [owner(folder), preset, basis.abi, basis.settings, ...basis.keys].join('\n'));
                        const siblings = yield* fs.glob(`*/.cmake/${CLIENT}/basis`, { root: parent });
                        const unused = siblings.map((at) => resolve(parent, dirname(at), '..', '..')).filter(configuration.unused);
                        const retire = Effect.fnUntraced(function* (directory: string) {
                            const client = join(directory, '.cmake', CLIENT);
                            const lock = new FileLock(join(client, 'build.lock'));
                            const retired = readBasis(client).pipe(Effect.map(({ origin, name }) => origin === owner(directory) && name !== undefined && !configuration.declared.has(name)));
                            yield* Effect.acquireUseRelease(
                                Effect.sync(() => lock.tryLock()),
                                (held) => Effect.when(fs.remove(directory, { recursive: true, force: true }), held ? retired : Effect.succeed(false)),
                                (held) => Effect.sync(() => held && lock.unlock()),
                            );
                        });
                        yield* Effect.forEach(unused, retire, { discard: true });
                        return reply;
                    }),
                }),
            );
            const { projects, targets, tidy, ninja, vcpkg } = configured;
            const located = (at: string) => NxWorkspace.relativize(folder, resolve(folder, at));
            const database = analyzing ? yield* NxWorkspace.decodeOptionalFile(Commands, join(folder, 'compile_commands.json')) : Option.none();
            const compiled = Option.getOrElse(database, Array.empty).map(({ output }) => located(output));
            const objects = Map.groupBy(compiled, (output) => output.slice(0, output.indexOf('.dir/', output.lastIndexOf('CMakeFiles/')) + '.dir'.length));
            const folders = new Map(projects.map(({ root, directory }) => [located(directory), root] as const));
            const directories = new Map(projects.map(({ root, directory }) => [root, directory] as const));
            const byRoot = Map.groupBy(targets, Struct.get('root'));
            const artifacts = new Map(targets.flatMap(({ root, artifacts: held = [] }) => held.map(({ path }) => [located(path), root] as const)));
            const query = (...asked: readonly string[]) =>
                ninja.pipe(
                    Effect.fromOption,
                    Effect.flatMap((program) => run([program, '-C', folder, '-f', join(folder, configured.rules), ...asked], shell)),
                    Effect.map(({ stdout }) => Option.some(stdout)),
                    Effect.catchTag(['ExitError', 'NoSuchElementError'], () => Effect.succeedNone),
                );
            const planned = (units: readonly string[]) => Effect.map(query('-n', ...units), (stdout) => Option.flatMap(stdout, (text) => Option.liftPredicate(stepsOf(text).map(Struct.get('name')), (steps) => steps.length > 0 || text.includes('ninja: no work to do.'))));
            const installedPorts = yield* Effect.cached(
                vcpkg.pipe(
                    Option.map(({ installed, triplet }) => Effect.map(NxWorkspace.list(join(installed, 'vcpkg', 'info')), (files) => new Set(files.filter(String.endsWith(`_${triplet}.list`)).map((file) => file.split('_')[0])))),
                    Effect.transposeOption,
                ),
            );
            return {
                attempt,
                live,
                ...Struct.pick(configured, ['configuration', 'installPrefix']),
                member: Effect.fnUntraced(function* ({ name, data: { root } }: ProjectGraphProjectNode) {
                    const own = byRoot.get(root) ?? [];
                    const directory = directories.get(root);
                    const languages = new Set(own.flatMap(({ compileGroups = [] }) => compileGroups.map(Struct.get('language'))));
                    const locations = Array.dedupe([...own.flatMap(({ paths }) => Array.fromNullishOr(paths?.build)).map((at) => resolve(folder, at)), ...Array.fromNullishOr(directory)]);
                    yield* locations.length > 0 || Option.exists(yield* installedPorts, (ports) => ports.has(name)) ? Effect.void : Effect.fail(NxError.of({ _tag: 'Unsupported', expected: `a preset providing ${root}`, actual: preset }, name));
                    return {
                        root,
                        directory: directory ?? folder,
                        units: Array.dedupe(own.flatMap((target) => (compiled.length === 0 || target.type === 'UTILITY' ? [target.name] : (objects.get(posix.join(target.paths?.build ?? '.', 'CMakeFiles', `${target.name}.dir`)) ?? [])))),
                        benchmarks: own.flatMap(Struct.get('executables')),
                        fixesDirs: Array.dedupe(tidy.filter(({ language }) => languages.size === 0 || languages.has(language)).flatMap(({ fixesDir }) => (isAbsolute(fixesDir) ? [fixesDir] : locations.map((at) => resolve(at, fixesDir))))),
                    };
                }),
                generated: Effect.fnUntraced(function* ({ directory, units }: { readonly directory: string; readonly units: readonly string[] }, built: readonly string[], components: readonly unknown[]) {
                    const sources = new Set(yield* configured.installed(directory, components));
                    const kept = PathFilter.select(built.map((at) => (at.startsWith('!') ? at : PathFilter.include(at, { dot: true, subtree: 'inherit' }))));
                    const inputs = units.length === 0 || sources.size === 0 ? Option.none() : yield* query('-t', 'inputs', '-E', ...units);
                    return Option.toArray(inputs)
                        .flatMap(String.split('\n'))
                        .filter((at) => {
                            const path = resolve(folder, at);
                            const file = NxWorkspace.relativize(workspaceRoot, path);
                            return path !== folder && NxWorkspace.ancestorsOrSelf(path).some((each) => sources.has(each)) && (!NxWorkspace.isContained(file) || PathFilter.excludes(kept, file));
                        });
                }),
                build: Effect.fnUntraced(function* <M extends { readonly root: string; readonly units: readonly string[] }>(held: readonly string[], members: Array.NonEmptyReadonlyArray<M>, forwarded: readonly string[], report: (member: M, exit: Exit.Exit<string, Error>) => Effect.Effect<unknown> = () => Effect.void) {
                    const units = Array.dedupe(members.flatMap(Struct.get('units')));
                    const total = members.length > 1 ? Option.map(yield* planned(units), tally) : Option.none();
                    const plans = yield* Effect.forEach(members, (member) => Effect.map(Option.isSome(total) ? planned(member.units) : Effect.succeedNone, (plan) => ({ member, plan })), { concurrency: availableParallelism() });
                    const told = (plan: Option.Option<readonly string[]>, ended: ReturnType<typeof stepsOf>) => ended.flatMap(({ name, text }) => (Option.exists(plan, Array.contains(name)) ? [text] : [])).join('');
                    const progress = yield* Ref.make({ tail: '', pending: [...plans], counts: Record.empty<string, number>(), messages: stepsOf('') });
                    const observe = Effect.fnUntraced(function* (chunk: string) {
                        const { tail, pending, counts, messages } = yield* Ref.get(progress);
                        const parts = `${tail}${chunk}`.split(STEP);
                        const finished = parts
                            .slice(0, -1)
                            .flatMap(stepsOf)
                            .filter(({ failed }) => failed.length === 0);
                        const done = Record.union(counts, tally(finished.map(Struct.get('name'))), (a, b) => a + b);
                        const output = [...messages, ...finished.filter(({ text }) => text.trim().includes('\n'))];
                        const [complete, waiting] = Array.partition(
                            pending,
                            Filter.fromPredicate(({ plan }) => Option.exists(Option.all([plan, total]), ([names, all]) => names.length > 0 && names.every((name) => done[name] === all[name] && all[name] !== undefined))),
                        );
                        yield* Ref.set(progress, { pending: waiting, counts: done, messages: output, tail: parts.at(-1) ?? '' });
                        yield* Effect.forEach(complete, ({ member, plan }) => report(member, Exit.succeed(told(plan, output))), { discard: true });
                    });
                    const args = [...held, '--target', ...units, ...forwarded];
                    const keepGoing = members.length > 1 && Option.isSome(ninja) ? [...(args.includes('--') ? [] : ['--']), '-k', '0'] : [];
                    const built = yield* run(['cmake', '--build', ...args, ...keepGoing], { ...live, stdout: outputStream(Option.isSome(total) ? observe : undefined) }).pipe(Effect.exit);
                    const transcript = Exit.match(built, { onFailure: (cause) => cause.reasons.filter(Cause.isFailReason).map(Struct.get('error')).find(Schema.is(ExitError))?.stdout ?? '', onSuccess: (result) => result.stdout });
                    const steps = stepsOf(transcript);
                    const roots = new Set(members.map(Struct.get('root')));
                    const failures = steps
                        .filter((step) => step.failed.length > 0)
                        .map(({ text, failed }) => {
                            const output = located(failed[0] ?? '');
                            return { text, failed, root: artifacts.get(output) ?? findProjectForPath(output, folders) };
                        });
                    const attribute = Effect.fnUntraced(function* (error: ExitError, { member, plan }: (typeof plans)[number]) {
                        const pending = yield* planned(member.units);
                        const reached = new Set([...member.units, ...(yield* query('-t', 'inputs', ...member.units)).pipe(Option.getOrElse(() => '')).split('\n')]);
                        const blocking = failures.filter(({ failed, root }) => root === member.root || failed.some((output) => reached.has(output)));
                        const own = blocking.filter(({ root }) => root === member.root);
                        return yield* Match.value({ finished: blocking.length === 0 && failures.some(({ root }) => root !== undefined && roots.has(root)) && Option.exists(pending, Array.isReadonlyArrayEmpty), stopped: own.length === 0 && blocking.some(({ root }) => root !== undefined && roots.has(root)) }).pipe(
                            Match.when({ finished: true }, () => Effect.succeed(told(plan, steps))),
                            Match.when({ stopped: true }, () => Effect.interrupt),
                            Match.orElse(() => Effect.fail(blocking.length === 0 ? error : ExitError.of({ ...error, stdout: (own.length === 0 ? blocking : own).map(Struct.get('text')).join('') }))),
                        );
                    });
                    return yield* Effect.forEach(
                        plans,
                        Effect.fnUntraced(function* (each) {
                            const exit = yield* built.pipe(
                                Effect.map((result) => (Option.isSome(each.plan) ? told(each.plan, steps) : result.stdout) + result.stderr),
                                Effect.catchTag('ExitError', (error) => (Option.isSome(total) && failures.length > 0 && error.reason._tag === 'Exited' ? attribute(error, each) : Effect.fail(error))),
                                Effect.exit,
                            );
                            return { member: each.member, exit };
                        }),
                        { concurrency: availableParallelism() },
                    );
                }),
            };
        });
    }

    stage(project: ProjectGraphProjectNode, { configure, build }: typeof CMakeTree.PresetStep.Type, flags: readonly string[], built?: readonly string[]) {
        return Effect.gen({ self: this }, function* () {
            const fs = yield* FileSystem.FileSystem;
            const { values, positionals } = parseArgs({ args: [...flags], strict: false, options: { prefix: { type: 'string' }, component: { type: 'string', multiple: true } } });
            const configured = yield* this.configure(configure, undefined, [...(build ?? []), ...flags]);
            const member = yield* configured.member(project);
            const units = built === undefined ? member.units : yield* configured.generated(member, built, values.component === undefined ? [] : [...values.component, ...positionals]);
            const selected = String.isNonEmpty(configured.configuration) ? ['--config', configured.configuration] : [];
            yield* Effect.forEach(build === undefined || units.length === 0 ? [] : yield* configured.build([...build, ...selected], [{ ...member, units }], []), ({ exit }) => exit, { discard: true });
            const prefix = resolve(configured.live.cwd, typeof values.prefix === 'string' ? values.prefix : yield* Effect.fromOption(configured.installPrefix, () => NxError.of({ _tag: 'Missing', expected: 'CMAKE_INSTALL_PREFIX or --prefix' }, project.name)));
            const stage = yield* fs.makeTempDirectoryScoped();
            const windows = process.platform === 'win32';
            const staged = join(stage, windows ? 'payload' : prefix);
            yield* run(['cmake', '--install', member.directory, ...selected, ...flags, ...(windows ? ['--prefix', staged] : [])], { ...configured.live, env: { ...configured.live.env, DESTDIR: windows ? '' : stage } });
            return { prefix, staged };
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const tally = (names: readonly string[]): Record.ReadonlyRecord<string, number> => Record.map(Array.groupBy(names, identity), Array.length);
const stepsOf = (output: string) => output.split(STEP).flatMap((text) => Array.fromNullishOr(/^\[\d+\/\d+\] (?<name>.*)/v.exec(text)?.groups?.['name']).map((name) => ({ name, text, failed: /^FAILED: (?:\[code=\d+\] )?(?<outputs>.*)$/mv.exec(text)?.groups?.['outputs']?.trim().split(' ') ?? [] })));

// --- [PRESETS]

const byType = Match.discriminator('type');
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
const presetEnvironment = (entries: readonly PresetEntry[]) => Record.fromEntries(entries.toReversed().flatMap(({ preset: { environment = {} } }) => Record.toEntries(environment)));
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

// --- [VCPKG]

const registries = Effect.fnUntraced(function* (manifest: string) {
    const files = ['vcpkg.json', 'vcpkg-configuration.json'].map((name) => join(manifest, name));
    const entries = yield* Effect.forEach(files, (file) => NxWorkspace.decodeOptionalFile(Registries, file).pipe(Effect.map(Option.map((document) => ({ file, document })))), UNBOUNDED);
    return Array.getSomes(entries);
});
const named = (dependencies: typeof Dependencies.Type = []) => dependencies.map((dependency) => (Predicate.isString(dependency) ? dependency : dependency.name));
const overlayPorts = Effect.fnUntraced(function* (directory: string) {
    const entries = yield* NxWorkspace.list(directory);
    const folders = entries.includes('vcpkg.json') || entries.includes('CONTROL') ? [directory] : entries.map((entry) => join(directory, entry)).filter((path) => statSync(path, { throwIfNoEntry: false })?.isDirectory());
    const found = yield* Effect.forEach(
        folders,
        Effect.fnUntraced(function* (root) {
            const manifest = join(root, 'vcpkg.json');
            const control = join(root, 'CONTROL');
            const document = Option.map(yield* NxWorkspace.decodeOptionalFile(Port, manifest), ({ name, dependencies }) => ({ root, manifest, name, dependencies: named(dependencies) }));
            return Option.isSome(document) ? document : Option.map(yield* NxWorkspace.read(control), (text) => ({ root, manifest: control, name: /^source:[\t ]*(?<name>\S+)/imv.exec(text)?.groups?.['name'] ?? basename(root), dependencies: Array.empty<string>() }));
        }),
        UNBOUNDED,
    );
    return Array.getSomes(found);
});

// --- [FILE_API]

const locate = Effect.fnUntraced(function* (folder: string) {
    const reply = join(folder, '.cmake/api/v1/reply');
    const names = (yield* NxWorkspace.list(reply)).toSorted();
    const newest = (kind: string) => names.findLast(String.startsWith(`${kind}-`))?.slice(kind.length);
    const stamp = yield* Effect.fromNullishOr(newest('index'));
    const error = newest('error');
    return yield* error !== undefined && error > stamp ? Effect.fail(new Cause.NoSuchElementError(join(reply, `error${error}`))) : Effect.succeed({ folder, reply, index: `index${stamp}` });
});

const readPresets = Effect.fnUntraced(function* (workspaceRoot: string, tree: string, variables: Record.ReadonlyRecord<string, string | undefined>, args: readonly string[] = []) {
    const sourceDir = join(workspaceRoot, tree);
    const cli = parseArgs({ args: [...args], tokens: true, strict: false, allowPositionals: true, options: Struct.Record(['A', 'B', 'C', 'D', 'G', 'T', 'U', 'toolchain', 'install-prefix'], { type: 'string' } as const) });
    const values = Record.filter(cli.values, Predicate.isString);
    const changes = cli.tokens.flatMap((token) => (token.kind === 'option' && (token.name === 'D' || token.name === 'U') && token.value !== undefined ? [{ option: token.name, word: token.value }] : []));

    const hostSystemName = type().replace(/^Windows_NT$/v, 'Windows');
    const baseMacros = (fileDir: string): Record.ReadonlyRecord<string, string> => ({ sourceDir, sourceParentDir: dirname(sourceDir), sourceDirName: basename(sourceDir), fileDir, hostSystemName, pathListSep: delimiter, dollar: '$' });
    const expandMacros = (text: string, macros: Record.ReadonlyRecord<string, string>, environment: Record.ReadonlyRecord<string, string | null> = {}, seen: ReadonlySet<string> = new Set()): string =>
        text.replaceAll(MACRO, (macro, ns: string | undefined, key: string) =>
            Match.value(ns).pipe(
                Match.when('penv', () => variables[key] ?? ''),
                Match.when('env', () => (seen.has(key) ? '' : Record.get(environment, key).pipe(Option.match({ onNone: () => variables[key] ?? '', onSome: (v) => (v === null ? '' : expandMacros(v, macros, environment, new Set(seen).add(key))) })))),
                Match.when(undefined, () => macros[key] ?? macro),
                Match.orElse(() => macro),
            ),
        );
    const follow = (file: string, stack: ReadonlySet<string> = new Set()): Effect.Effect<readonly (readonly [string, typeof Presets.Type])[], PlatformError.PlatformError | NxError, FileSystem.FileSystem> =>
        stack.has(file)
            ? Effect.fail(NxError.of({ _tag: 'Refused', detail: 'Cyclic include among presets files', findings: [file, ...stack] }, file))
            : Effect.gen(function* () {
                  const doc = yield* NxWorkspace.decodeFile(Presets, file, { root: workspaceRoot });
                  const folder = join(workspaceRoot, posix.dirname(file));
                  const next = new Set(stack).add(file);
                  const macros = baseMacros(folder);
                  const nested = yield* Effect.forEach(doc.include ?? [], (at) => follow(NxWorkspace.relativize(workspaceRoot, resolve(folder, expandMacros(at, macros))), next), UNBOUNDED);
                  return [[file, doc] as const, ...nested.flat()];
              });
    const user = posix.join(tree, 'CMakeUserPresets.json');
    const project = yield* follow(posix.join(tree, 'CMakePresets.json'));
    const read = Record.fromEntries([...project, ...(yield* follow(user).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed([]))))]);
    const indexKind = (kind: Step) => {
        const entries = new Map(Record.toEntries(read).flatMap(([file, doc]) => (doc[`${kind}Presets`] ?? []).map((preset) => [preset.name, { preset, fileDir: join(workspaceRoot, posix.dirname(file)), version: doc.version ?? 1 }] as const)));
        return new Map(entries.keys().map((name) => [name, presetLineage(entries, name)] as const));
    };
    const kinds = { configure: indexKind('configure'), build: indexKind('build'), test: indexKind('test'), package: indexKind('package') };
    const lineage = (kind: Step, name: string) => kinds[kind].get(name) ?? [];
    const stated = <K extends keyof typeof Preset.Type>(kind: Step, name: string, key: K) => lineage(kind, name).find(({ preset }) => preset[key] !== undefined);
    const valueOf = <K extends keyof typeof Preset.Type>(kind: Step, name: string, key: K) => stated(kind, name, key)?.preset[key];
    const mergedEnv = (kind: Step, name: string, configure = valueOf(kind, name, 'configurePreset')) => {
        const [self, ...parents] = lineage(kind, name);
        const inherit = configure !== undefined && valueOf(kind, name, 'inheritConfigureEnvironment') !== false;
        return { ...presetEnvironment(parents), ...(inherit && presetEnvironment(lineage('configure', configure))), ...self?.preset.environment };
    };
    const expandFor = (kind: Step, name: string, system: string = hostSystemName) => {
        const configurePresetName = kind === 'configure' ? name : (valueOf(kind, name, 'configurePreset') ?? '');
        const generator = values['G'] ?? valueOf('configure', configurePresetName, 'generator') ?? '';
        const environment = mergedEnv(kind, name);
        return (text: string, origin?: PresetEntry) => {
            const folder = origin !== undefined && origin.version >= 12 ? origin.fileDir : lineage(kind, name)[0]?.fileDir;
            return expandMacros(text, { ...baseMacros(folder ?? sourceDir), presetName: name, configurePresetName, generator, hostSystemName: system }, environment);
        };
    };
    const effective = new Map(
        kinds.configure.entries().map(([name, entries]) => {
            const expand = expandFor('configure', name);
            const field = (key: 'binaryDir' | 'toolchainFile' | 'installDir') => expand(valueOf('configure', name, key) ?? '', stated('configure', name, key));
            const binary = resolve(sourceDir, values['B'] ?? field('binaryDir'));
            const raw = Record.fromEntries(entries.toReversed().flatMap((entry) => Record.collect(entry.preset.cacheVariables ?? {}, (key, value) => [key, { entry, value }] as const)));
            const preset = Record.map(raw, ({ value, entry }) => {
                const item = Predicate.isObject(value) ? value.value : value;
                return Predicate.isString(item) ? expand(item, entry) : item?.toString().toUpperCase();
            });
            const cache = changes.reduce((prior, { option, word }) => (option === 'U' ? Record.filter(prior, (_, key) => !matchesGlob(key, word)) : Record.set(prior, word.split(/[:=]/v)[0] ?? '', word.slice(word.indexOf('=') + 1))), Record.filter(preset, Predicate.isString));
            const environment = Record.map(mergedEnv('configure', name), (text) => (text === null ? undefined : expand(text)));
            const env = (key: string) => (Record.has(environment, key) ? environment[key] : variables[key]);
            const toolchain = values['toolchain'] ?? [field('toolchainFile'), cache['CMAKE_TOOLCHAIN_FILE'], env('CMAKE_TOOLCHAIN_FILE')].find(Boolean);
            const files = [toolchain, cache['VCPKG_CHAINLOAD_TOOLCHAIN_FILE'], values['C']]
                .filter(Predicate.isString)
                .filter(String.isNonEmpty)
                .map((at) => (existsSync(resolve(binary, at)) ? resolve(binary, at) : resolve(sourceDir, at)));
            return [name, { binary, cache, env, environment, files, install: values['install-prefix'] ?? field('installDir') }] as const;
        }),
    );
    const value = (name: string, key: string) => effective.get(name)?.cache[key];
    const cacheVariable = (name: string, key: string) => Option.fromUndefinedOr(value(name, key));
    const binaryDir = (name: string) => effective.get(name)?.binary ?? sourceDir;
    const manifestsByDir = yield* Cache.make({ capacity: Number.POSITIVE_INFINITY, lookup: registries });
    const overlays = yield* Cache.make({ capacity: Number.POSITIVE_INFINITY, lookup: overlayPorts });
    const includes = yield* Cache.make({ capacity: Number.POSITIVE_INFINITY, lookup: (file: string) => Effect.sync(() => CMakeLists.read(workspaceRoot, NxWorkspace.relativize(workspaceRoot, file)).files) });
    const ports = Effect.fnUntraced(function* (name: string) {
        const { files = [], env = (key: string) => variables[key], binary = sourceDir } = effective.get(name) ?? {};
        const variable = (key: string) => cacheVariable(name, key);
        const directory = resolve(sourceDir, value(name, 'VCPKG_MANIFEST_DIR') ?? '.');
        const manifests = yield* Cache.get(manifestsByDir, directory);
        const declared = manifests.flatMap(({ document }) => [document.configuration, document['vcpkg-configuration'], document]).filter(Predicate.isNotUndefined);
        const options = Option.toArray(variable('VCPKG_INSTALL_OPTIONS')).flatMap(String.split(';'));
        const overlay = Record.map(OVERLAYS, (keyName, key) => {
            const flag = `--${key}=`;
            const pathsFromArgs = [...Option.toArray(variable(keyName)).flatMap(String.split(';')), ...options.filter(String.startsWith(flag)).map((arg) => arg.slice(flag.length))];
            const paths = (entries: readonly string[]) => entries.filter(String.isNonEmpty).map((at) => resolve(sourceDir, at));
            return Array.dedupe([...paths(pathsFromArgs), ...declared.flatMap((held) => (held[key] ?? []).map((at) => resolve(directory, at))), ...paths((env(keyName) ?? '').split(delimiter))]);
        });
        const staged = options.flatMap((option) => Array.fromNullishOr(/^--x-(?:buildtrees|packages)-root=(?<dir>.+)$/v.exec(option)?.groups?.['dir']));
        const features = Option.toArray(variable('VCPKG_MANIFEST_FEATURES')).flatMap(String.split(';'));
        const defaults = !Option.exists(variable('VCPKG_MANIFEST_NO_DEFAULT_FEATURES'), (held) => /^(?:1|on|true|y|yes)$/iv.test(held));
        const direct = manifests.flatMap(({ document }) => [...named(document.dependencies), ...[...features, ...(defaults ? (document['default-features'] ?? []) : [])].flatMap((feature) => named(document.features?.[feature]?.dependencies))]);
        const fs = yield* FileSystem.FileSystem;
        const triplets = yield* Effect.forEach(['VCPKG_TARGET_TRIPLET', 'VCPKG_HOST_TRIPLET'], (key) =>
            Effect.findFirst(
                Option.toArray(variable(key)).flatMap((triplet) => overlay['overlay-triplets'].map((folder) => join(folder, `${triplet}.cmake`))),
                (file) => fs.exists(file),
            ),
        );
        const found = (yield* Effect.forEach(overlay['overlay-ports'], (at) => Cache.get(overlays, at), UNBOUNDED)).flat();
        const held = new Map(found.toReversed().map((port) => [port.name, port] as const));
        const relative = (at: string) => NxWorkspace.relativize(workspaceRoot, resolve(sourceDir, at));
        const installed = relative(value(name, 'VCPKG_INSTALLED_DIR') ?? join(binary, 'vcpkg_installed'));
        const toolchains = Array.dedupe((yield* Effect.forEach([...files, ...Array.getSomes(triplets)], (at) => Cache.get(includes, at), UNBOUNDED)).flat());
        return {
            installed,
            manifests: manifests.map(({ file }) => relative(file)),
            overlays: overlay['overlay-ports'].map(relative).filter(NxWorkspace.isContained),
            caches: [...(manifests.length === 0 ? [] : [installed]), ...staged.map(relative)],
            toolchains,
            sources: [...manifests.map(({ file }) => relative(file)), ...toolchains],
            platforms: Record.fromEntries(
                manifests
                    .flatMap(({ document }) => [document, ...Record.values(document.features ?? {})])
                    .flatMap(({ dependencies = [] }) => dependencies.flatMap((dependency) => (Predicate.isString(dependency) || dependency.platform === undefined ? [] : [[dependency.name, dependency.platform.match(/[!&\(\),\|]|[^\s!&\(\),\|]+/gv) ?? []] as const]))),
            ),
            selected: Reach.from(direct, (port) => held.get(port)?.dependencies ?? []),
            ports: [...held.values()].map((port) => ({ ...port, root: relative(port.root), manifest: relative(port.manifest) })).filter(({ root }) => NxWorkspace.isWorkspacePath(root)),
        };
    });
    const visible = (kind: Step, name: string, system?: string): boolean => {
        const origin = stated(kind, name, 'condition');
        const condition = origin?.preset.condition;
        const expand = expandFor(kind, name, system);
        const configure = valueOf(kind, name, 'configurePreset');
        return (
            lineage(kind, name)[0]?.preset.hidden !== true &&
            (condition === null || condition === undefined || (!collectStrings(condition).some((text) => text.includes('$vendor{')) && evaluateCondition(condition, (text) => expand(text, origin)))) &&
            (kind === 'configure' || (configure !== undefined && visible('configure', configure, system)))
        );
    };
    const configures = [...kinds.configure.keys()].filter((name) => visible('configure', name));
    const defaultsFor = (kind: Exclude<Step, 'configure'>) => {
        const names = [...kinds[kind].keys()].filter((name) => visible(kind, name));
        return new Map(names.toReversed().map((name) => [valueOf(kind, name, 'configurePreset'), name] as const));
    };
    const defaultsByPreset = { build: defaultsFor('build'), test: defaultsFor('test'), package: defaultsFor('package') };
    const plainPlan = (configure: string) => ({ name: configure, configure, build: defaultsByPreset.build.get(configure), test: defaultsByPreset.test.get(configure), package: defaultsByPreset.package.get(configure) });
    const workflows = Record.values(read)
        .flatMap(({ workflowPresets = [] }) => workflowPresets)
        .filter(({ steps }) => steps[0].type === 'configure' && steps.every(({ type: kind, name }) => kinds[kind].has(name) && visible(kind, name)))
        .map(({ name, steps }) => {
            const plain = plainPlan(steps[0].name);
            const pick = (kind: Exclude<Step, 'configure'>) => steps.find((each) => each.type === kind)?.name ?? plain[kind];
            return { ...plain, name: kinds.configure.has(name) && name !== plain.configure ? `workflow-${name}` : name, build: pick('build'), test: pick('test'), package: pick('package') };
        });
    return {
        read,
        user,
        tracked: project.map(([file]) => file),
        configures,
        planned: [...configures.map((configure) => workflows.find(({ name }) => name === configure) ?? plainPlan(configure)), ...workflows.filter(({ name, configure }) => name !== configure)],
        platforms: Record.collect(HOSTS, (platform, system) => ({ platform, held: [...kinds.configure.keys()].some((name) => visible('configure', name, system)) })).flatMap(({ platform, held }) => (held ? [platform] : [])),
        binaryDir,
        declared: kinds.configure,
        unused: (folder: string) => values['B'] === undefined && folder !== sourceDir && NxWorkspace.isWorkspacePath(NxWorkspace.relativize(sourceDir, folder)) && !effective.values().some(({ binary }) => NxWorkspace.isContained(NxWorkspace.relativize(folder, binary))),
        value,
        outputs: (name: string) => Array.dedupe(['ARCHIVE', 'LIBRARY', 'RUNTIME'].flatMap((kind) => Option.toArray(cacheVariable(name, `CMAKE_${kind}_OUTPUT_DIRECTORY`)))).map((at) => NxWorkspace.relativize(workspaceRoot, resolve(binaryDir(name), at))),
        compileJobs: (name: string) =>
            Option.gen(function* () {
                const pool = yield* cacheVariable(name, 'CMAKE_JOB_POOL_COMPILE');
                const pools = yield* cacheVariable(name, 'CMAKE_JOB_POOLS');
                return Number((yield* Array.findFirst(pools.split(';'), String.startsWith(`${pool}=`))).slice(pool.length + 1));
            }).pipe(Option.getOrUndefined),
        ports,
        configuration: (build: readonly string[]) => {
            const parsed = parseArgs({ args: [...build], strict: false, allowPositionals: true, options: Struct.Record(['preset', 'config'], { type: 'string' } as const) });
            const options = Record.filter(parsed.values, Predicate.isString);
            return options['config'] ?? valueOf('build', options['preset'] ?? '', 'configuration');
        },
        tidy: (name: string) =>
            LANGUAGES.flatMap((language) =>
                cacheVariable(name, `CMAKE_${language}_CLANG_TIDY`)
                    .pipe(Option.filter(String.isNonEmpty), Option.toArray)
                    .map((launcher) => {
                        const tokens = launcher.split(';');
                        const leading = Array.takeWhile(tokens, (word) => !word.startsWith('-'));
                        const unwrapped = Array.dropWhile(leading, (word) => TIDY_WRAPPERS.has(basename(word, '.exe').toLowerCase()));
                        const { 'config-file': file } = parseArgs({ args: launcher.replaceAll(/(?<=^|;)-(?!-)/gv, '--').split(';'), options: { 'config-file': { type: 'string' } }, strict: false, allowPositionals: true }).values;
                        return {
                            launcher,
                            tool: Array.isReadonlyArrayNonEmpty(unwrapped) ? unwrapped : leading,
                            config: Option.map(Option.liftPredicate(file, Predicate.isString), (at) => NxWorkspace.relativize(workspaceRoot, resolve(binaryDir(name), at))),
                            fixes: Option.exists(cacheVariable(name, `CMAKE_${language}_CLANG_TIDY_EXPORT_FIXES_DIR`), String.isNonEmpty),
                        };
                    }),
            ),
        basis: (name: string, files: readonly string[]) => {
            const { cache = {}, env = (key: string) => variables[key], environment = {}, install = '' } = effective.get(name) ?? {};
            const initialized = [...LANGUAGES.map((language) => `CMAKE_${language}_COMPILER_LAUNCHER`), 'TOOLCHAIN_LTO_CACHE_DIR'];
            const toolchain = Record.filter(cache, (_, key) => !initialized.includes(key) && /^(?:CMAKE_(?:.*_COMPILER(?:_.*)?|.*_FLAGS(?:_.*)?|GENERATOR.*|OSX_.*|SYSTEM_.*|SYSROOT.*|TOOLCHAIN_FILE|MSVC_RUNTIME_LIBRARY)|VCPKG_(?:.*_TRIPLET|CHAINLOAD_TOOLCHAIN_FILE)|TOOLCHAIN_(?:LTO|SANITIZERS))$/v.test(key));
            const inputs = [sourceDir, values['G'] ?? valueOf('configure', name, 'generator'), values['A'] ?? valueOf('configure', name, 'architecture'), values['T'] ?? valueOf('configure', name, 'toolset'), toolchain, files.map((file) => [file, hashFile(join(workspaceRoot, file))])];
            const abi = hashObject([...inputs, ABI.map(env), COMPILERS.map(env)]);
            const settings = hashObject([name, env('CMAKE_SYSTEM_ENVIRONMENT_ID'), cache, install, initialized.map(env), Record.filter(environment, (_, key) => !CACHE_ENVIRONMENT.has(key)), Record.values(OVERLAYS).map(env)]);
            return { abi, settings, initialized, keys: Array.dedupe([...Record.keys(cache), ...(String.isNonEmpty(install) ? ['CMAKE_INSTALL_PREFIX'] : [])]), caches: VCPKG_CACHES.map(env).filter(Predicate.isString).filter(String.isNonEmpty) };
        },
        buildJobs: (name: string | undefined) => Option.liftPredicate(name === undefined ? 0 : (valueOf('build', name, 'jobs') ?? 0), (jobs) => jobs > 0).pipe(Option.getOrUndefined),
        testJobs: (name: string) => {
            const jobs = lineage('test', name).find(({ preset }) => preset.execution?.jobs !== undefined)?.preset.execution?.jobs ?? 1;
            return jobs === '' || jobs === 0 ? undefined : jobs;
        },
        testEnvironment: (test: string, configure: string) => {
            const testing = mergedEnv('test', test, configure);
            return externalEnv(Record.values(testing).filter(Predicate.isString), new Set(Record.keys(Record.filter(testing, Predicate.isString))));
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
        ]).filter((key) => !CACHE_ENVIRONMENT.has(key)),
    };
});

const loadReply = Effect.fnUntraced(function* (workspaceRoot: string, cwd: string, located: Effect.Success<ReturnType<typeof locate>>, selected?: string) {
    const read = <S extends Schema.Top>(schema: S, { jsonFile }: { readonly jsonFile: string }) => NxWorkspace.decodeFile(schema, join(located.reply, jsonFile));
    const kinds = yield* Effect.flatMap(read(Index, { jsonFile: located.index }), ({ reply }) => Effect.fromNullishOr(reply[CLIENT]));
    const readQuery = <K extends keyof typeof Queries>(kind: K) => read(Queries[kind], kinds[kind]);
    const [{ paths, configurations }, { toolchains }, { entries }] = yield* Effect.all([readQuery('codemodel-v2'), readQuery('toolchains-v1'), readQuery('cache-v2')], UNBOUNDED);
    yield* resolve(paths.source) === cwd && resolve(paths.build) === located.folder ? Effect.void : Effect.fail(new Cause.NoSuchElementError(`CMake File API reply at ${located.reply} belongs to ${paths.source} and ${paths.build}`));
    const cache = new Map(entries.filter(({ value }) => value.length > 0).map(({ name, value }) => [name, value] as const));
    const variable = (name: string) => Option.fromUndefinedOr(cache.get(name));
    const vcpkg = Option.all({ installed: variable('VCPKG_INSTALLED_DIR'), triplet: variable('VCPKG_TARGET_TRIPLET') });
    const wanted = selected ?? cache.get('CMAKE_DEFAULT_BUILD_TYPE');
    const model = configurations.find(({ name }) => name === wanted) ?? configurations[0];
    const projects = yield* Effect.forEach(model.projects, ({ directoryIndexes: [first] }) => Effect.map(Effect.fromNullishOr(model.directories[first]), (at) => ({ root: NxWorkspace.relativize(workspaceRoot, resolve(paths.source, at.source)), directory: resolve(paths.build, at.build) })));
    const targets = yield* Effect.forEach([...model.targets, ...(model.abstractTargets ?? [])], (listed) => Effect.zipWith(read(Target, listed), Effect.fromNullishOr(projects[listed.projectIndex]), (target, { root }) => ({ ...target, root })), UNBOUNDED);
    const byId = new Map(targets.map((target) => [target.id, target] as const));
    const linked = targets.flatMap((target) => [...(target.dependencies ?? []), ...(target.linkLibraries ?? []), ...(target.interfaceLinkLibraries ?? [])].flatMap(({ id = '' }) => Array.fromNullishOr(byId.get(id))).map((held) => [target, held] as const));
    const owners = targets.filter(({ name }) => BENCHMARK_TARGETS.has(name));
    const benchmarked = new Set(Reach(targets, linked).reach(owners, 'incoming'));
    return {
        ...located,
        ninja: Option.filter(variable('CMAKE_GENERATOR'), String.startsWith('Ninja')).pipe(Option.flatMap(() => variable('CMAKE_MAKE_PROGRAM'))),
        rules: cache.get('CMAKE_GENERATOR') === 'Ninja Multi-Config' ? `build-${model.name}.ninja` : 'build.ninja',
        configuration: model.name,
        installPrefix: variable('CMAKE_INSTALL_PREFIX'),
        installed: Effect.fnUntraced(function* (directory: string, components: readonly unknown[]) {
            const start = model.directories.findIndex(({ build }) => resolve(paths.build, build) === directory);
            const reached = Reach.from([start], (index) => model.directories[index]?.childIndexes ?? []).flatMap((index) => Array.fromNullishOr(model.directories[index]));
            const installers = (yield* Effect.forEach(reached, (each) => read(Directory, each), UNBOUNDED)).flatMap(Struct.get('installers'));
            return installers
                .filter(({ component, isExcludeFromAll }) => (components.length === 0 ? isExcludeFromAll !== true : components.includes(component)))
                .flatMap(({ type: kind, paths: held = [] }) => held.map((path) => resolve(kind === 'target' || kind === 'export' ? paths.build : paths.source, Predicate.isString(path) ? path : path.from)));
        }),
        vcpkg,
        projects,
        targets: targets.filter(({ abstract, imported }) => abstract !== true && imported !== true).map((target) => ({ ...target, executables: target.type === 'EXECUTABLE' && benchmarked.has(target) ? (target.artifacts ?? []).map(({ path }) => resolve(paths.build, path)) : [] })),
        tidy: toolchains.flatMap(({ language }) => (Option.isNone(variable(`CMAKE_${language}_CLANG_TIDY`)) ? [] : Option.toArray(variable(`CMAKE_${language}_CLANG_TIDY_EXPORT_FIXES_DIR`)).map((fixesDir) => ({ language, fixesDir })))),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { CMakeTree };
