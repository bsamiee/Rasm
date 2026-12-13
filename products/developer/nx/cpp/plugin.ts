import { basename, dirname, join, posix } from 'node:path';
import { env, platform } from 'node:process';
import { DependencyType, escapeGlob, type RawProjectGraphDependency } from '@nx/devkit';
import { findProjectForPath, quoteShellArg } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, FileSystem, Option, Predicate, Record, Schema, Struct } from 'effect';
import { executableTargets } from '#/executable-targets';
import { CMakeLists } from '#/cmake-lists';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SOURCES = ['default', '^default'] as const;
const HOST = [{ env: 'CMAKE_SYSTEM_ENVIRONMENT_ID' }, { runtime: 'cmake --version' }] as const;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(Schema.Struct({ ...Struct.Record(['outputPath', 'baselinesPath', 'ledgerPath'], Schema.optionalKey(Schema.NonEmptyString)), hostPackages: Schema.Record(Schema.NonEmptyString, Schema.NonEmptyString).pipe(Schema.optionalKey) })) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const locate = (base: string, at: string) => posix.relative(base, at) || '.';
const emit = <A, B>(selected: readonly A[], make: (held: Array.NonEmptyReadonlyArray<A>) => readonly B[]) => Array.match(selected, { onEmpty: Array.empty<B>, onNonEmpty: make });
const describe = (description: string, command: string, ...args: string[]) => ({ description, help: { command, example: { args } } });
const configured = <R extends { readonly configuration: { readonly name: string } }>(held: Array.NonEmptyReadonlyArray<R>, optionsOf: (row: R) => object) => ({
    options: optionsOf(held[0]),
    configurations: Record.fromIterableWith(held, (row) => [row.configuration.name, optionsOf(row)] as const),
    defaultConfiguration: held[0].configuration.name,
});
const allocateName = (name: string, allocated: ReadonlySet<string>): string => (allocated.has(name) ? allocateName(`workflow-${name}`, allocated) : name);

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/CMakePresets.json',
    options: Options,
    technology: 'cpp',
    versionActions: true,
    dependencies: true,
    hooks: {
        preTasksExecution: (_, { id }) => {
            env['NX_CPP_RUN_ID'] = id;
        },
    },
    nodes: (_missed, context) =>
        Effect.fnUntraced(function* (file) {
            const { workspaceRoot, options } = context;
            const fs = yield* FileSystem.FileSystem;
            const tree = posix.dirname(file);
            const listFile = posix.join(tree, CMakeLists.filename);
            const lists = yield* NxWorkspace.read(join(workspaceRoot, listFile)).pipe(Effect.map(Option.map((text) => new CMakeLists({ text, file: listFile }))));
            return yield* Option.match(lists, {
                onNone: () => Effect.succeed({ sources: [file], installed: [join(workspaceRoot, listFile)] }),
                onSome: Effect.fnUntraced(function* (cmakeLists) {
                    const [{ CMakeTree }, { run }] = yield* Effect.all([Effect.promise(() => import('#/cmake-tree')), Effect.promise(() => import('@rasm/process/child/run'))]);
                    const source = new CMakeTree({ workspaceRoot, tree });
                    const configureTarget = context.targetName('configure');
                    const host = [...HOST, context.platformInput];
                    const { stdout } = yield* run(['cmake', '--list-presets=all'], { cwd: join(workspaceRoot, tree) });
                    const shown = new Map(Array.chunksOf(stdout.split(/^Available (?<kind>\w+) presets:$/mu).slice(1), 2).map(([kind, names = '']) => [kind, new Set(names.matchAll(/(?<=^ {2}").+?(?="(?: +- .*)?$)/gmu).map(([name]) => name))] as const));
                    const presets = yield* source.presets;
                    const presetFiles = Record.keys(presets.read);
                    const names = new Set(presets.declared.map(Struct.get('name')));
                    yield* source.prune(names);
                    const presetOf = (step: 'build' | 'test' | 'package', configure: string) => {
                        const stated = Record.values(presets.read).flatMap((read) => read[`${step}Presets`] ?? []);
                        const byName = Record.fromIterableWith(stated, (preset) => [preset.name, preset] as const);
                        const configureOf = (preset: { readonly configurePreset?: string; readonly inherits?: string | readonly string[] }): Option.Option<string> =>
                            Option.orElse(Option.fromUndefinedOr(preset.configurePreset), () => Array.findFirst(Array.ensure(preset.inherits ?? []), (parent) => Option.flatMap(Record.get(byName, parent), configureOf)));
                        return stated.find((preset) => shown.get(step)?.has(preset.name) === true && Option.contains(configureOf(preset), configure))?.name;
                    };
                    const configures = [...(shown.get('configure') ?? [])];
                    const plainPlan = (configure: string) => ({ name: configure, configure, build: presetOf('build', configure), test: presetOf('test', configure), package: presetOf('package', configure) });
                    const workflows = Record.values(presets.read)
                        .flatMap(({ workflowPresets = [] }) => workflowPresets)
                        .filter(({ name }) => shown.get('workflow')?.has(name) === true)
                        .map(({ name, steps }) => {
                            const plain = plainPlan(steps[0].name);
                            const step = (type: 'build' | 'test' | 'package') => steps.find((each) => each.type === type)?.name ?? plain[type];
                            return { ...plain, name, build: step('build'), test: step('test'), package: step('package') };
                        });
                    const [, aliases] = Array.mapAccum(
                        workflows.filter(({ name, configure }) => name !== configure),
                        names.union(new Set(workflows.map(Struct.get('name')))),
                        (allocated, workflow) => {
                            const name = names.has(workflow.name) ? allocateName(workflow.name, allocated) : workflow.name;
                            return [allocated.union(new Set([name])), { ...workflow, name }] as const;
                        },
                    );
                    const planned = [...configures.map((configure) => workflows.find((workflow) => workflow.name === configure && workflow.configure === configure) ?? plainPlan(configure)), ...aliases];
                    const testable = new Set(planned.filter(({ test }) => test !== undefined).map(Struct.get('configure')));
                    const readings = Array.getSomes(
                        yield* Effect.forEach(
                            configures,
                            Effect.fnUntraced(function* (preset) {
                                const record = presets.record(preset);
                                const reply = yield* source.reply(record);
                                const [tested, vcpkg] = yield* Effect.all([reply.failed === undefined && testable.has(preset) ? reply.tested : Effect.succeed(new Map<string, boolean>()), reply.vcpkg], { concurrency: 'unbounded' });
                                const { ports, triplets, tripletRoots } = Option.getOrElse(vcpkg, () => ({ ports: [], triplets: [], tripletRoots: [] }));
                                const selectedTriplets = new Set(triplets);
                                const overlayRoots = new Set(tripletRoots);
                                const rooted = [
                                    ...reply.projects.map(({ directories, ...project }) => ({
                                        ...project,
                                        manifest: posix.join(project.root, CMakeLists.filename),
                                        artifacts: Array.empty<string>(),
                                        tested: directories.some(({ directory }) => tested.has(directory)),
                                        appRuntimeTests: directories.some(({ directory }) => tested.get(directory) === true),
                                    })),
                                    ...ports.map((port) => ({ ...port, manifest: posix.join(port.root, 'vcpkg.json'), install: false, tested: false, appRuntimeTests: false })),
                                ];
                                const folder = reply.built('.');
                                const targets = [...reply.targets, ...reply.imported];
                                const sourcePath = (at: string) => {
                                    const ancestors = NxWorkspace.ancestorsOrSelf(at);
                                    return NxWorkspace.isWorkspacePath(at) && (folder === '.' || !ancestors.includes(folder)) && !Option.exists(reply.manifest, ({ installed }) => ancestors.includes(installed));
                                };
                                const observed = Array.dedupe([...rooted.map(Struct.get('manifest')), ...reply.recorded, ...triplets, ...targets.flatMap(({ files, linkFiles, backtraceGraph }) => [...files, ...linkFiles, ...backtraceGraph.files.map(reply.source)])])
                                    .filter(sourcePath)
                                    .map(escapeGlob);
                                const held = new Set((yield* context.glob(observed)).flat());
                                const kept = rooted.filter((member) => held.has(member.manifest));
                                const roots = new Set(kept.map(Struct.get('root')));
                                const enclosing = new Set(kept.flatMap(({ root }) => NxWorkspace.ancestors(root)));
                                const portOf = new Map(ports.flatMap(({ root, artifacts }) => artifacts.map((artifact) => [artifact, root] as const)));
                                const byId = new Map(targets.map((target) => [target.id, target] as const));
                                const executablesByRoot = executableTargets(reply, options.hostPackages);
                                const portById = new Map(
                                    reply.imported.flatMap((target) => Option.toArray(Array.findFirst([...(target.artifacts ?? []).map(({ path }) => reply.built(path)), ...target.backtraceGraph.files.map(reply.source)], (path) => Option.fromUndefinedOr(portOf.get(path)))).map((root) => [target.id, root] as const)),
                                );
                                const use = (id: string | undefined, seen: ReadonlySet<string>): readonly (typeof targets)[number][] => {
                                    const target = id === undefined || seen.has(id) ? undefined : byId.get(id);
                                    return target === undefined ? [] : [target, ...(target.interfaceCompileDependencies ?? []).flatMap((dependency) => use(dependency.id, seen.union(new Set([target.id]))))];
                                };
                                const linked = reply.targets.flatMap(({ root, calledFrom, linkLibraries = [], interfaceLinkLibraries = [], compileDependencies = [], interfaceCompileDependencies = [], objectDependencies = [], orderDependencies = [], dependencies = [] }) => {
                                    const transitive = new Set(dependencies.flatMap(({ id = '' }) => byId.get(id)?.dependencies ?? []).map(Struct.get('id')));
                                    return [...linkLibraries, ...interfaceLinkLibraries, ...compileDependencies, ...interfaceCompileDependencies, ...objectDependencies, ...orderDependencies, ...dependencies.filter(({ id }) => !transitive.has(id))].map(({ id, backtrace }) => {
                                        const target = id === undefined ? undefined : byId.get(id);
                                        return { from: root, to: target?.imported === true ? portById.get(target.id) : target?.root, at: calledFrom(backtrace) };
                                    });
                                });
                                const inputs = Array.dedupe([...reply.recorded, ...triplets]).filter((at) => held.has(at));
                                const manifest = Option.filter(reply.manifest, (stated) => inputs.includes(stated.manifest));
                                return {
                                    preset,
                                    folder,
                                    buildType: reply.buildType,
                                    inputs,
                                    memberInputs: inputs.filter((at) => selectedTriplets.has(at) || posix.extname(at) !== '.cmake' || !overlayRoots.has(posix.dirname(at))),
                                    failed: reply.failed,
                                    recorded: reply.recorded,
                                    listed: [...observed, ...reply.globbed.map(Struct.get('glob')).filter(NxWorkspace.isContained)],
                                    drift: reply.failed === undefined ? yield* reply.drift(context.glob) : [],
                                    tidy: reply.tidy,
                                    cachePatterns: reply.cachePatterns,
                                    vcpkg: manifest,
                                    stamps: [record, join(reply.reply, reply.index), join(reply.folder, 'CMakeCache.txt'), ...Array.fromNullishOr(reply.failed), ...manifest.pipe(Option.map(Struct.get('configuration')), Option.toArray)],
                                    globs: Array.dedupe(reply.globbed.filter(({ matched }) => Array.isReadonlyArrayEmpty(matched) || matched.some((at) => inputs.includes(at))).map(Struct.get('glob'))).filter((at) => NxWorkspace.isContained(at) && !NxWorkspace.ancestors(at).includes(folder)),
                                    edges: linked.flatMap(({ from, to, at }): readonly RawProjectGraphDependency[] => {
                                        const target = to ?? from;
                                        const sourceFile = at.find((each) => held.has(each));
                                        const edge: RawProjectGraphDependency = sourceFile === undefined ? { source: from, target, type: DependencyType.implicit } : { source: from, target, type: DependencyType.static, sourceFile };
                                        return from === target || !roots.has(from) || !roots.has(target) ? [] : [edge];
                                    }),
                                    members: yield* Effect.forEach(
                                        kept,
                                        Effect.fnUntraced(function* (member) {
                                            const own = reply.targets.filter((target) => target.root === member.root);
                                            const buildable = own.filter(({ abstract }) => abstract !== true);
                                            const programs = executablesByRoot[member.root] ?? [];
                                            const benchmarks = programs.filter(Struct.get('benchmark'));
                                            const packed = member.manifest.endsWith(CMakeLists.filename) && (yield* fs.exists(join(workspaceRoot, member.directory, 'CPackConfig.cmake')));
                                            const usage = Array.dedupeWith(
                                                own.flatMap(({ id, compileDependencies = [], interfaceCompileDependencies = [] }) => [...compileDependencies, ...interfaceCompileDependencies].flatMap((dependency) => use(dependency.id, new Set([id])))),
                                                (left, right) => left.id === right.id,
                                            );
                                            const includeInputs = Array.dedupe([...own.flatMap(({ includePaths, interfacePaths }) => [...includePaths, ...interfacePaths]), ...usage.flatMap(Struct.get('interfacePaths'))])
                                                .filter((at) => sourcePath(at) && !enclosing.has(at) && !NxWorkspace.ancestorsOrSelf(at).includes(member.root))
                                                .map((at) => NxWorkspace.fileset(at, '**/*'));
                                            return {
                                                ...member,
                                                install: member.install && (packed || own.length + member.artifacts.length > 0),
                                                interfaceRoots: new Set(
                                                    own
                                                        .flatMap(({ interfaceLinkLibraries = [] }) => interfaceLinkLibraries)
                                                        .flatMap(({ id }) => Array.fromNullishOr(id === undefined ? undefined : byId.get(id)))
                                                        .filter(({ imported, root }) => imported !== true && root !== member.root)
                                                        .map(Struct.get('root')),
                                                ),
                                                appRuntimeTests: member.appRuntimeTests || buildable.some(({ type, appRuntime }) => type === 'EXECUTABLE' && appRuntime),
                                                runnable: buildable.some(({ type }) => type === 'EXECUTABLE'),
                                                testHost: Option.getOrUndefined(Array.findFirst(programs, ({ host }) => Option.fromUndefinedOr(host))),
                                                packed,
                                                versioned: packed && (yield* Effect.flatMap(fs.readFileString(join(workspaceRoot, member.manifest)), (text) => Effect.isSuccess(new CMakeLists({ text, file: member.manifest }).version))),
                                                targets: Array.dedupe(buildable.map(Struct.get('name'))),
                                                executables: Array.dedupe(benchmarks.flatMap(Struct.get('artifacts')).map(({ path }) => reply.built(path))),
                                                benchmarkHost: Option.getOrUndefined(Array.findFirst(benchmarks, ({ host }) => Option.fromUndefinedOr(host))),
                                                languages: Array.dedupe(own.flatMap(({ compileGroups = [] }) => compileGroups.map(Struct.get('language')))),
                                                hasAbstractTargets: own.length > buildable.length,
                                                artifacts: Array.dedupe([...member.artifacts, ...buildable.flatMap(({ artifacts = [], generatedArtifacts }) => [...artifacts.map(({ path }) => reply.built(path)), ...generatedArtifacts])]),
                                                inputs: Array.dedupe([...own.flatMap(({ files, linkFiles, backtraceGraph }) => [...files, ...linkFiles, ...backtraceGraph.files.map(reply.source)]), ...usage.flatMap(Struct.get('interfaceFiles'))]).filter((at) => held.has(at)),
                                                includeInputs,
                                            };
                                        }),
                                        { concurrency: 'unbounded' },
                                    ),
                                };
                            }, Effect.catchNoSuchElement),
                            { concurrency: 'unbounded' },
                        ),
                    );
                    const [top] = cmakeLists.project;
                    const named = top === undefined || /\$(?:ENV|CACHE)?\{/u.test(top.value) ? basename(dirname(join(workspaceRoot, file))).toLowerCase() : top.value;
                    const roots = new Map([tree, ...readings.flatMap(({ members }) => members.map(Struct.get('root')))].map((root) => [root, root] as const));
                    const configurations = planned.flatMap((plan) =>
                        readings
                            .filter(({ preset }) => preset === plan.configure)
                            .map((reading) => ({
                                ...reading,
                                ...plan,
                                outside: reading.memberInputs.filter((input) => (findProjectForPath(input, roots) ?? tree) === tree),
                                testEnvironment: plan.test === undefined ? [] : presets.testEnvironment(plan.test, plan.configure),
                                step: { configure: plan.configure, build: plan.build === undefined ? Array.make(locate(tree, reading.folder)) : Array.make('--preset', plan.build) },
                            })),
                    );
                    const memberships = configurations.flatMap((configuration) => configuration.members.map((member) => ({ configuration, member })));
                    const installRoots = new Map(
                        configurations.map((configuration) => {
                            const { members } = configuration;
                            const reach = (held: ReadonlySet<string>): ReadonlySet<string> => {
                                const next = held.union(new Set(members.filter(({ root }) => held.has(root)).flatMap(({ interfaceRoots }) => [...interfaceRoots])));
                                return next.size === held.size ? held : reach(next);
                            };
                            return [configuration, reach(new Set(members.filter(({ install, runnable }) => install && runnable).map(Struct.get('root'))))] as const;
                        }),
                    );
                    const configurePresets = Record.fromIterableWith(planned, ({ name, configure }) => [name, { presets: [{ configure }] }] as const);
                    const cmake = context.executor('cmake');
                    const buildTarget = context.targetName('build');
                    const installTarget = context.targetName('install');
                    const equivalentStep = Schema.toEquivalence(CMakeTree.PresetStep);
                    const projects = Record.fromIterableWith(roots.keys(), (root) => {
                        const clangTidy = [...NxWorkspace.ancestors(root).map((at) => NxWorkspace.fileset(at, '.clang-tidy')), NxWorkspace.fileset(root, '**', '.clang-tidy')];
                        const rows = memberships
                            .filter(({ member }) => member.root === root)
                            .map(({ configuration, member }) => ({
                                configuration,
                                member,
                                test: member.tested ? configuration.test : undefined,
                                builtStep: { configure: configuration.configure, ...(member.targets.length > 0 && { build: configuration.step.build }) },
                                inputs: [...configuration.outside, ...configuration.memberInputs.filter((at) => findProjectForPath(at, roots) === member.root), ...member.inputs],
                                tidyFiles: configuration.tidy.flatMap(({ config }) => Option.match(config, { onNone: () => clangTidy, onSome: (at) => [at].filter(NxWorkspace.isContained).map((held) => NxWorkspace.fileset(held)) })),
                            }));
                        const name = rows[0]?.member.name ?? named;
                        const contained = rows.filter(({ configuration }) => NxWorkspace.isContained(configuration.folder));
                        const runnable = contained.filter(({ configuration }) => configuration.tidy.length === 0).toSorted((left, right) => Number(right.test !== undefined) - Number(left.test !== undefined));
                        const building = runnable.filter(({ member }) => member.targets.length + member.artifacts.length > 0);
                        const linted = contained.filter(({ member, configuration }) => configuration.tidy.length > 0 && configuration.tidy.every(({ fixesDir }) => fixesDir === undefined) && configuration.tidy.some(({ language }) => member.languages.includes(language)));
                        const fixing = contained.filter(({ member, configuration }) => configuration.tidy.some(({ fixesDir, language }) => fixesDir !== undefined && member.languages.includes(language)));
                        const tested = runnable.flatMap((row) => Array.fromNullishOr(row.test).map((preset) => ({ ...row, preset })));
                        const testHost = Option.getOrUndefined(Array.findFirst(tested, ({ member }) => Option.fromUndefinedOr(member.testHost)));
                        const benchmarking = building.filter(({ member, configuration }) => member.executables.length > 0 && configuration.buildType === 'Release');
                        const installing = runnable.filter(({ member, configuration }) => member.install && installRoots.get(configuration)?.has(member.root) === true);
                        const covered = Array.dedupe(tested.flatMap(({ configuration, member }) => configuration.members.filter((other) => other.tested && other.targets.length > 0 && other.directory !== member.directory && NxWorkspace.ancestors(other.directory).includes(member.directory)).map(Struct.get('name'))));
                        const benchmarkHost = Option.getOrUndefined(Array.findFirst(benchmarking, ({ member }) => Option.fromUndefinedOr(member.benchmarkHost)));
                        const runner = testHost ?? benchmarkHost;
                        const cachedTests = testHost === undefined && !tested.some(({ member, configuration }) => member.appRuntimeTests || configuration.members.some((other) => covered.includes(other.name) && other.appRuntimeTests));
                        const testEnvironment = Array.dedupe(tested.flatMap(({ configuration }) => configuration.testEnvironment)).map((variable) => ({ env: variable }));
                        const packing = runnable.flatMap((row) => Array.fromNullishOr(row.member.packed ? row.configuration.package : undefined).map((preset) => ({ ...row, preset })));
                        const manifests = Array.dedupeWith(
                            configurations.flatMap(({ vcpkg }) => Option.toArray(vcpkg)).filter(({ manifest }) => findProjectForPath(manifest, roots) === root),
                            (left, right) => left.manifest === right.manifest,
                        );
                        const programs = Array.dedupe(linted.flatMap(({ configuration }) => configuration.tidy.flatMap(({ launcher }) => launcher.split(';', 1)))).filter((program) => !posix.isAbsolute(program));
                        const taskInputs = (selected: readonly (typeof rows)[number][], ...filesets: readonly string[]) => [
                            ...SOURCES,
                            ...Array.dedupe([...[...presetFiles, ...selected.flatMap(Struct.get('inputs'))].map((at) => NxWorkspace.fileset(at)), ...selected.flatMap(({ member }) => member.includeInputs), ...filesets]),
                            ...host,
                            ...(platform === 'darwin' && selected.some(({ inputs }) => inputs.some((input) => input.endsWith('.metal'))) ? [{ runtime: 'xcrun --sdk macosx --show-sdk-build-version && xcrun --sdk macosx metal --version | head -n 1' }] : []),
                        ];
                        const tidySteps = (selected: readonly (typeof rows)[number][]) => Array.dedupeWith(selected.map(Struct.get('configuration')).map(Struct.get('step')), equivalentStep);
                        const configuring = root === tree && configures.length > 0;
                        const configuredInputs = [...Array.dedupe([...presetFiles.map((at) => NxWorkspace.fileset(at)), ...configurations.flatMap(({ inputs, globs }) => [...inputs.map((at) => NxWorkspace.fileset(at)), ...globs.map((glob) => posix.join('{workspaceRoot}', glob))])]), ...host];
                        const versioned = packing.some(({ member }) => member.versioned);
                        const targets = [
                            ...emit(building, (held) => [
                                {
                                    verb: 'build',
                                    target: {
                                        executor: cmake,
                                        parallelism: false,
                                        cache: true,
                                        ...configured(held, ({ builtStep, member }) => ({ tree, presets: [builtStep], outputs: member.artifacts.map((at) => NxWorkspace.fileset(at)) })),
                                        inputs: taskInputs(held),
                                        metadata: held.some(({ member }) => member.targets.length > 0) ? describe(`Builds ${name} targets with CMake`, 'cmake --build', '--verbose') : describe(`Installs vcpkg port ${name} by configuring a CMake tree with cmake --preset`, 'cmake --help', '--fresh'),
                                    },
                                },
                            ]),
                            ...emit(configuring ? configures : [], (held) => [
                                {
                                    verb: 'check',
                                    tool: 'cpp',
                                    target: {
                                        executor: cmake,
                                        parallelism: false,
                                        inputs: configuredInputs,
                                        options: { tree, presets: held.map((configure) => ({ configure })), graphed: true },
                                        cache: true,
                                        metadata: describe(`Validates CMake configure presets of ${name} and verifies no ungraphed projects were added`, 'cmake --help', '--fresh'),
                                    },
                                },
                                {
                                    verb: 'configure',
                                    target: {
                                        executor: cmake,
                                        parallelism: false,
                                        inputs: configuredInputs,
                                        options: { tree, presets: held.map((configure) => ({ configure })) },
                                        configurations: configurePresets,
                                        metadata: { ...describe(`Configures CMake preset trees of ${name} and records File API replies`, 'cmake --help', '--fresh'), lineage: Record.fromIterableWith(held, (configure) => [configure, presets.lineage(configure)] as const) },
                                    },
                                },
                            ]),
                            ...emit(linted, (held) => [
                                {
                                    verb: 'check',
                                    ...(configuring && { tool: 'clang-tidy' }),
                                    target: {
                                        executor: cmake,
                                        parallelism: false,
                                        options: { tree, presets: tidySteps(held) },
                                        configurations: Record.fromIterableWith(held, ({ configuration }) => [configuration.name, { presets: [configuration.step] }] as const),
                                        cache: true,
                                        inputs: [...taskInputs(held, ...held.flatMap(Struct.get('tidyFiles'))), ...programs.map((program) => ({ runtime: `${quoteShellArg(program)} --version` }))],
                                        metadata: describe(`Checks ${name} with clang-tidy through CMake lint presets`, 'cmake --build', '--verbose'),
                                    },
                                },
                            ]),
                            ...emit(fixing, (held) => [
                                {
                                    verb: 'fix',
                                    target: {
                                        executor: cmake,
                                        parallelism: false,
                                        options: { tree, presets: tidySteps(held) },
                                        configurations: Record.fromIterableWith(held, ({ configuration }) => [configuration.name, { presets: [configuration.step] }] as const),
                                        inputs: taskInputs(held, ...held.flatMap(Struct.get('tidyFiles'))),
                                        metadata: describe(`Applies clang-tidy fixes exported by CMake fix presets to ${name}`, 'clang-apply-replacements --help', '--ignore-insert-conflict'),
                                    },
                                },
                            ]),
                            ...emit(tested, (held) => [
                                {
                                    verb: testHost === undefined ? 'test' : 'test-host',
                                    target: {
                                        executor: cmake,
                                        parallelism: false,
                                        cache: cachedTests,
                                        ...configured(held, ({ preset, member, configuration }) => ({ tree, presets: [{ configure: configuration.configure }], commands: [['ctest', '--preset', preset, '--test-dir', locate(tree, member.directory)]] })),
                                        dependsOn: [`^${buildTarget}`, ...(building.length > 0 ? [buildTarget] : []), ...emit(covered, () => [{ projects: covered, target: buildTarget }])],
                                        inputs: [...taskInputs(held), ...testEnvironment, ...emit(covered, () => [{ input: 'default', projects: covered }])],
                                        metadata: describe(`Runs ${testHost === undefined ? '' : `${testHost} host `}CTest suites of ${name}`, 'ctest --help', '--output-on-failure'),
                                    },
                                },
                            ]),
                            ...emit(benchmarking, (held) => {
                                const base = configured(held, ({ builtStep, member }) => {
                                    const outputDir = options.outputPath === undefined ? posix.join(member.directory, 'bench') : posix.join(context.resolveOutput(options.outputPath, root, name), 'bench');
                                    return {
                                        tree,
                                        presets: [builtStep],
                                        executables: member.executables,
                                        outputDir,
                                        ...NxWorkspace.benchmarkPaths({ root, name }, context),
                                    };
                                });
                                return [
                                    {
                                        verb: 'bench',
                                        target: {
                                            executor: context.executor('bench'),
                                            parallelism: false,
                                            cache: false,
                                            ...base,
                                            configurations: { ...base.configurations, update: { updateBaseline: true }, smoke: { smoke: true } },
                                            inputs: taskInputs(held),
                                            metadata: describe(`Runs Release Google Benchmark executables of ${name} with Mann-Whitney U-test regression gating`, 'cmake --build', '--updateBaseline'),
                                        },
                                    },
                                ];
                            }),
                            ...emit(installing, (held) => {
                                const separateBuild = building[0]?.configuration.name === held[0].configuration.name && held.every(({ builtStep }) => builtStep.build !== undefined);
                                const prerequisites = Array.dedupe(held.flatMap(({ member, configuration }) => configuration.members.filter((other) => other.install && member.interfaceRoots.has(other.root)).map(Struct.get('name'))));
                                const dependsOn = [...(separateBuild ? [buildTarget] : []), ...emit(prerequisites, (dependencies) => [{ projects: [...dependencies], target: installTarget, params: 'forward' as const }])];
                                return [
                                    {
                                        verb: 'install',
                                        target: {
                                            executor: cmake,
                                            parallelism: false,
                                            cache: false,
                                            ...configured(held, ({ member, builtStep }) => ({ tree, presets: [separateBuild ? { configure: builtStep.configure } : builtStep], installDirectory: locate(tree, member.directory) })),
                                            ...(dependsOn.length > 0 && { dependsOn }),
                                            inputs: taskInputs(held),
                                            metadata: describe(`Installs ${name} under the install prefix of its configure preset or a --prefix argument`, 'cmake --install', '--prefix', 'stage'),
                                        },
                                    },
                                ];
                            }),
                            ...emit(packing, (held) => [
                                {
                                    verb: 'pack',
                                    ...(versioned && { release: true }),
                                    target: {
                                        executor: cmake,
                                        parallelism: false,
                                        cache: true,
                                        ...configured(held, ({ preset, builtStep, member, configuration }) => {
                                            const archives = options.outputPath === undefined ? posix.join(member.directory, 'packages') : posix.join(context.resolveOutput(options.outputPath, root, name), 'cpack');
                                            const packed = ['cpack', '--preset', preset, '--config', locate(configuration.folder, posix.join(member.directory, 'CPackConfig.cmake')), '-B', locate(configuration.folder, member.directory), '-D', `CPACK_OUTPUT_FILE_PREFIX=${locate(configuration.folder, archives)}`];
                                            return { tree, presets: [builtStep], commands: [['cmake', '-E', 'rm', '-rf', locate(tree, archives)], packed], outputs: [NxWorkspace.fileset(archives)] };
                                        }),
                                        inputs: taskInputs(held),
                                        metadata: describe(`Packages ${name} with CPack`, 'cpack --help', '--verbose'),
                                    },
                                },
                            ]),
                            ...emit(manifests, (held) => [
                                context.upgrade({
                                    options: {
                                        cwd: root,
                                        commands: Array.map(held, ({ manifest, installed }) => {
                                            const apply = Array.make('vcpkg', 'x-update-baseline', `--x-manifest-root=${locate(root, posix.dirname(manifest))}`, `--x-install-root=${locate(root, installed)}`, '--x-wait-for-lock');
                                            return { apply, preview: [...apply, '--dry-run', '--quiet'] };
                                        }),
                                    },
                                    inputs: held.map(({ manifest }) => NxWorkspace.fileset(posix.dirname(manifest), '{vcpkg,vcpkg-configuration}.json')),
                                    description: `Moves the baselines of ${held.map(Struct.get('manifest')).join(', ')} to the newest commit of each registry`,
                                    help: 'vcpkg help x-update-baseline',
                                }),
                            ]),
                        ];
                        const active = [...building, ...linted, ...fixing, ...tested, ...installing, ...packing];
                        const governed = active.length > 0 ? active : rows;
                        const governing = configuring ? configures : governed.map(({ configuration }) => configuration.configure);
                        const platforms = Option.all(governing.map((preset) => presets.platforms(preset))).pipe(
                            Option.map((sets) => sets.flat()),
                            Option.filter(Array.isReadonlyArrayNonEmpty<typeof NxWorkspace.Platform.Type>),
                            Option.getOrUndefined,
                        );
                        const cleaned = Array.dedupe([...(configuring ? readings.map(Struct.get('folder')) : []), ...manifests.map(Struct.get('installed'))]).filter(NxWorkspace.isContained);
                        const cached = configuring ? Array.dedupe(readings.flatMap(Struct.get('cachePatterns'))) : [];
                        const project = {
                            name,
                            ...(benchmarking.length > 0 && { tags: [benchmarkHost === undefined ? 'bench:headless' : 'bench:host'] }),
                            ...((platforms !== undefined || runner !== undefined) && { metadata: { ...(platforms !== undefined && { platforms }), ...(runner !== undefined && { host: runner }) } }),
                            ...(versioned && { release: {} }),
                            ...((configuring || manifests.length > 0) && {
                                clean: {
                                    ...(cleaned.length > 0 && { patterns: cleaned }),
                                    ...(cached.length > 0 && { cachePatterns: cached }),
                                    ...(manifests.length > 0 && { cacheFolders: [{ variable: 'VCPKG_DEFAULT_BINARY_CACHE' }, { variable: 'VCPKG_DOWNLOADS' }, { variable: 'X_VCPKG_REGISTRIES_CACHE' }] }),
                                },
                            }),
                            targets,
                        };
                        return [root, rows.some(({ member }) => member.hasAbstractTargets) || targets.length > 0 ? Option.some(project) : Option.none()] as const;
                    });
                    const graphed = Record.getSomes(projects);
                    const refresh = `nx run ${graphed[tree]?.name ?? named}:${configureTarget}`;
                    const unread = Array.difference(configures, readings.map(Struct.get('preset')));
                    const stale = readings.filter(({ drift }) => Array.isReadonlyArrayNonEmpty(drift));
                    const recorded = Array.dedupe(readings.flatMap(Struct.get('recorded')));
                    return {
                        projects: graphed,
                        warnings: [
                            ...emit(unread, (held) => [`${file}: no File API reply of configure presets ${held.join(', ')}, ${refresh} writes it`]),
                            ...readings.flatMap(({ preset, failed }) => Array.fromNullishOr(failed).map((error) => `${file}: configure preset ${preset} failed at ${error} and keeps its earlier projects, ${refresh} prints the failure`)),
                            ...emit(stale, (held) => {
                                const drifted = Array.groupBy(
                                    Array.dedupeWith(held.flatMap(Struct.get('drift')), (left, right) => left.change === right.change && left.at === right.at),
                                    ({ change }): string => change,
                                );
                                const changes = Record.collect(drifted, (change, rows) => `${change} ${rows.map(Struct.get('at')).join(', ')}`).join('; ');
                                return [`${file}: File API replies of configure presets ${held.map(Struct.get('preset')).join(', ')} predate their CMake inputs (${changes}), so the graph holds the projects and edges of an earlier configure, ${refresh} refreshes them`];
                            }),
                        ],
                        sources: Array.dedupe([...presets.tracked, listFile, ...readings.flatMap(Struct.get('inputs')), ...recorded.filter(NxWorkspace.isContained)]),
                        listings: Array.dedupe(readings.flatMap(Struct.get('listed'))),
                        installed: Array.dedupe([
                            ...Array.difference(Array.dedupe([presets.user, ...presetFiles]), presets.tracked).map((at) => join(workspaceRoot, at)),
                            ...configures.map((preset) => presets.record(preset)),
                            ...readings.flatMap(Struct.get('stamps')),
                            ...recorded.filter(Predicate.not(NxWorkspace.isContained)).map((at) => join(workspaceRoot, at)),
                        ]),
                        environment: presets.environment,
                        edges: Array.dedupeWith(
                            readings.flatMap(Struct.get('edges')).toSorted((left, right) => Number(left.type !== DependencyType.static) - Number(right.type !== DependencyType.static)),
                            (left, right) => left.source === right.source && left.target === right.target,
                        ),
                    };
                }),
            });
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
