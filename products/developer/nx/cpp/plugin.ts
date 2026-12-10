import { basename, dirname, join, posix } from 'node:path';
import { DependencyType, escapeGlob, type RawProjectGraphDependency } from '@nx/devkit';
import { findProjectForPath, quoteShellArg } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { paths } from '@rasm/nx/workspace/paths';
import type { Platform } from '@rasm/nx/workspace/platform';
import { Array, Effect, FileSystem, Option, Predicate, Record, Schema, Struct } from 'effect';
import { CMakeLists } from '#/cmake-lists';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SOURCES = ['default', '^default'] as const;
const HOST = [{ env: 'CMAKE_SYSTEM_ENVIRONMENT_ID' }, { runtime: 'cmake --version' }] as const;
const BENCHMARK_TARGETS = new Set(['benchmark::benchmark', 'benchmark::benchmark_main']);

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(Schema.Struct(Struct.Record(['outputPath', 'baselinesPath'], Schema.optionalKey(Schema.NonEmptyString)))) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const locate = (base: string, at: string) => posix.relative(base, at) || '.';
const emit = <A, B>(selected: readonly A[], make: (held: Array.NonEmptyReadonlyArray<A>) => readonly B[]) => Array.match(selected, { onEmpty: Array.empty<B>, onNonEmpty: make });
const describe = (description: string, command: string, ...args: string[]) => ({ description, help: { command, example: { args } } });
const configured = <R extends { readonly configuration: { readonly name: string } }>(held: Array.NonEmptyReadonlyArray<R>, optionsOf: (row: R) => object) => ({
    options: optionsOf(held[0]),
    configurations: Record.fromIterableWith(held, (row) => [row.configuration.name, optionsOf(row)] as const),
    defaultConfiguration: held[0].configuration.name,
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/CMakePresets.json',
    options: Options,
    technology: 'cpp',
    versionActions: true,
    dependencies: true,
    nodes: (_missed, context) =>
        Effect.fnUntraced(function* (file) {
            const { workspaceRoot, options } = context;
            const fs = yield* FileSystem.FileSystem;
            const tree = posix.dirname(file);
            const listFile = posix.join(tree, CMakeLists.filename);
            const lists = yield* fs.readFileString(join(workspaceRoot, listFile)).pipe(
                Effect.map((text) => Option.some(new CMakeLists({ text, file: listFile }))),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Option.none<CMakeLists>())),
            );
            return yield* Option.match(lists, {
                onNone: () => Effect.succeed({ sources: [file], installed: [join(workspaceRoot, listFile)] }),
                onSome: Effect.fnUntraced(function* (cmakeLists) {
                    const [{ CMakeTree }, { run }] = yield* Effect.all([Effect.promise(() => import('#/cmake-tree')), Effect.promise(() => import('@rasm/process/child/run'))]);
                    const source = new CMakeTree({ workspaceRoot, tree });
                    const configureTarget = context.targetName('configure');
                    const host = [...HOST, context.platformInput];
                    const hashed = (files: readonly string[], ...filesets: readonly string[]) => [...SOURCES, ...Array.dedupe([...files.map((at) => paths.fileset(at)), ...filesets]), ...host];
                    const { stdout } = yield* run(['cmake', '--list-presets=all'], { cwd: join(workspaceRoot, tree) });
                    const shown = new Map(Array.chunksOf(stdout.split(/^Available (?<kind>\w+) presets:$/mu).slice(1), 2).map(([kind, names = '']) => [kind, new Set(names.matchAll(/(?<=^ {2}").+?(?="(?: +- .*)?$)/gmu).map(([name]) => name))] as const));
                    const presets = yield* source.presets;
                    const presetFiles = Record.keys(presets.read);
                    yield* source.prune(new Set(presets.declared.map(Struct.get('name'))));
                    const presetOf = (step: 'build' | 'test' | 'package', configure: string) => {
                        const stated = Record.values(presets.read).flatMap((read) => read[`${step}Presets`] ?? []);
                        const byName = Record.fromIterableWith(stated, (preset) => [preset.name, preset] as const);
                        const configureOf = (preset: { readonly configurePreset?: string; readonly inherits?: string | readonly string[] }): Option.Option<string> =>
                            Option.orElse(Option.fromUndefinedOr(preset.configurePreset), () => Array.findFirst(Array.ensure(preset.inherits ?? []), (parent) => Option.flatMap(Record.get(byName, parent), configureOf)));
                        return stated.find((preset) => shown.get(step)?.has(preset.name) === true && Option.contains(configureOf(preset), configure))?.name;
                    };
                    const workflows = Record.values(presets.read).flatMap(({ workflowPresets = [] }) => workflowPresets);
                    const planned = Array.isReadonlyArrayNonEmpty(workflows)
                        ? workflows
                              .filter(({ name }) => shown.get('workflow')?.has(name) === true)
                              .map((workflow) => {
                                  const step = (type: string) => workflow.steps.find((each) => each.type === type)?.name;
                                  const configure = workflow.steps[0].name;
                                  return { name: workflow.name, configure, build: step('build'), test: step('test'), package: step('package') ?? presetOf('package', configure) };
                              })
                        : [...(shown.get('configure') ?? [])].map((name) => ({ name, configure: name, build: presetOf('build', name), test: presetOf('test', name), package: presetOf('package', name) }));
                    const configures = Array.dedupe(planned.map(Struct.get('configure')));
                    const readings = Array.getSomes(
                        yield* Effect.forEach(
                            configures,
                            Effect.fnUntraced(function* (preset) {
                                const record = presets.record(preset);
                                const reply = yield* source.reply(record);
                                const [tested, vcpkg] = yield* Effect.all([reply.tested, reply.vcpkg], { concurrency: 'unbounded' });
                                const { ports, triplets } = Option.getOrElse(vcpkg, () => ({ ports: [], triplets: [] }));
                                const rooted = [
                                    ...reply.projects.map(({ directories, ...project }) => ({ ...project, manifest: posix.join(project.root, CMakeLists.filename), artifacts: Array.empty<string>(), tested: directories.some((each) => tested.has(each.root) || tested.has(each.directory)) })),
                                    ...ports.map((port) => ({ ...port, manifest: posix.join(port.root, 'vcpkg.json'), install: false, tested: false })),
                                ];
                                const read = [...reply.files.inputs.map(({ path }) => reply.source(path)), ...triplets, ...reply.targets.flatMap(({ sources = [], interfaceSources = [] }) => [...sources, ...interfaceSources]).map(({ path }) => reply.source(path))];
                                const folder = reply.built('.');
                                const held = new Set((yield* context.glob(Array.dedupe([...rooted.map(Struct.get('manifest')), ...read]).map(escapeGlob), folder === '.' ? undefined : [posix.join(escapeGlob(folder), '**')])).flat());
                                const kept = rooted.filter((member) => held.has(member.manifest));
                                const roots = new Set(kept.map(Struct.get('root')));
                                const portOf = new Map(ports.flatMap(({ root, artifacts }) => artifacts.map((artifact) => [artifact, root] as const)));
                                const ownById = new Map(reply.targets.map((target) => [target.id, target] as const));
                                const benchmarkIds = new Set(reply.imported.filter(({ name }) => BENCHMARK_TARGETS.has(name)).map(Struct.get('id')));
                                const portById = new Map(
                                    reply.imported.flatMap((target) =>
                                        Option.toArray(Array.findFirst([...(target.artifacts ?? []).map(({ path }) => reply.built(path)), ...target.backtraceGraph.files.map(reply.source)], (path) => Option.fromUndefinedOr(portOf.get(path)))).map(
                                            (root) => [target.id, { root, interfaceSources: [], dependencies: target.dependencies ?? [] }] as const,
                                        ),
                                    ),
                                );
                                const resolve = (id: string = '') => ownById.get(id) ?? portById.get(id);
                                const linked = reply.targets.flatMap(({ root, calledFrom, linkLibraries = [], interfaceLinkLibraries = [], compileDependencies = [], interfaceCompileDependencies = [], objectDependencies = [], orderDependencies = [], dependencies = [] }) => {
                                    const transitive = new Set(dependencies.flatMap(({ id }) => resolve(id)?.dependencies ?? []).map(Struct.get('id')));
                                    return [...linkLibraries, ...interfaceLinkLibraries, ...compileDependencies, ...interfaceCompileDependencies, ...objectDependencies, ...orderDependencies, ...dependencies.filter(({ id }) => !transitive.has(id))].map(({ id, backtrace }) => ({
                                        from: root,
                                        other: resolve(id),
                                        at: calledFrom(backtrace),
                                    }));
                                });
                                const inputs = Array.dedupe([...reply.recorded, ...triplets]).filter((at) => held.has(at));
                                const manifest = Option.filter(reply.manifest, (stated) => inputs.includes(stated.manifest));
                                return {
                                    preset,
                                    folder,
                                    buildType: reply.buildType,
                                    inputs,
                                    failed: reply.failed,
                                    recorded: reply.recorded,
                                    listed: reply.globbed.map(Struct.get('glob')).filter(paths.isContained),
                                    drift: reply.failed === undefined ? yield* reply.drift(context.glob) : [],
                                    tidy: reply.tidy,
                                    cachePatterns: reply.cachePatterns,
                                    vcpkg: manifest,
                                    stamps: [record, join(reply.reply, reply.index), join(reply.folder, 'CMakeCache.txt'), ...Array.fromNullishOr(reply.failed), ...manifest.pipe(Option.map(Struct.get('configuration')), Option.toArray)],
                                    globs: Array.dedupe(reply.globbed.filter(({ matched }) => Array.isReadonlyArrayEmpty(matched) || matched.some((at) => inputs.includes(at))).map(Struct.get('glob'))).filter((at) => paths.isContained(at) && !paths.ancestors(at).includes(folder)),
                                    edges: linked.flatMap(({ from, other, at }): readonly RawProjectGraphDependency[] => {
                                        const target = other?.root ?? from;
                                        const sourceFile = at.find((each) => held.has(each));
                                        const edge: RawProjectGraphDependency = sourceFile === undefined ? { source: from, target, type: DependencyType.implicit } : { source: from, target, type: DependencyType.static, sourceFile };
                                        return from === target || !roots.has(from) || !roots.has(target) ? [] : [edge];
                                    }),
                                    members: yield* Effect.forEach(
                                        kept,
                                        Effect.fnUntraced(function* (member) {
                                            const own = reply.targets.filter((target) => target.root === member.root);
                                            const buildable = own.filter(({ abstract }) => abstract !== true);
                                            const packed = member.manifest.endsWith(CMakeLists.filename) && (yield* fs.exists(join(workspaceRoot, member.directory, 'CPackConfig.cmake')));
                                            return {
                                                ...member,
                                                packed,
                                                versioned: packed && (yield* Effect.flatMap(fs.readFileString(join(workspaceRoot, member.manifest)), (text) => Effect.isSuccess(new CMakeLists({ text, file: member.manifest }).version))),
                                                targets: Array.dedupe(buildable.map(Struct.get('name'))),
                                                executables: Array.dedupe(
                                                    buildable
                                                        .filter(({ type, linkLibraries = [] }) => type === 'EXECUTABLE' && linkLibraries.some(({ id = '' }) => benchmarkIds.has(id)))
                                                        .flatMap(({ artifacts = [] }) => artifacts)
                                                        .map(({ path }) => reply.built(path)),
                                                ),
                                                languages: Array.dedupe(own.flatMap(({ compileGroups = [] }) => compileGroups.map(Struct.get('language')))),
                                                hasAbstractTargets: own.length > buildable.length,
                                                artifacts: [...member.artifacts, ...Array.dedupe(buildable.flatMap(({ artifacts = [] }) => artifacts).map(({ path }) => reply.built(path)))],
                                                inputs: Array.dedupe(
                                                    [
                                                        ...[...own.flatMap((target) => [...(target.sources ?? []), ...(target.interfaceSources ?? [])]), ...linked.filter(({ from }) => from === member.root).flatMap(({ other }) => other?.interfaceSources ?? [])]
                                                            .filter(({ isGenerated }) => isGenerated !== true)
                                                            .map(({ path }) => path),
                                                        ...own.flatMap((target) => target.backtraceGraph.files),
                                                    ].map(reply.source),
                                                ).filter((at) => held.has(at) && !paths.ancestors(at).includes(member.root)),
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
                                outside: reading.inputs.filter((input) => (findProjectForPath(input, roots) ?? tree) === tree),
                                step: { configure: plan.configure, build: plan.build === undefined ? [locate(tree, reading.folder)] : ['--preset', plan.build] },
                            })),
                    );
                    const memberships = configurations.flatMap((configuration) => configuration.members.map((member) => ({ configuration, member })));
                    const families = Record.map(
                        Record.filter(
                            Record.fromIterableWith(presets.declared, (declared) => [declared.name, configures.filter((preset) => presets.lineage(preset).includes(declared.name))] as const),
                            Array.isReadonlyArrayNonEmpty,
                        ),
                        (family) => ({ presets: family.map((configure) => ({ configure })) }),
                    );
                    const cmake = context.executor('cmake');
                    const buildTarget = context.targetName('build');
                    const projects = Record.fromIterableWith(roots.keys(), (root) => {
                        const clangTidy = [...paths.ancestors(root).map((at) => paths.fileset(at, '.clang-tidy')), paths.fileset(root, '**', '.clang-tidy')];
                        const rows = memberships
                            .filter(({ member }) => member.root === root)
                            .map(({ configuration, member }) => ({
                                configuration,
                                member,
                                test: member.tested ? configuration.test : undefined,
                                builtStep: { configure: configuration.configure, ...(member.targets.length > 0 && { build: configuration.step.build }) },
                                inputs: [...configuration.outside, ...member.inputs],
                                tidyFiles: configuration.tidy.flatMap(({ config }) => Option.match(config, { onNone: () => clangTidy, onSome: (at) => [at].filter(paths.isContained).map((held) => paths.fileset(held)) })),
                            }));
                        const name = rows[0]?.member.name ?? named;
                        const contained = rows.filter(({ configuration }) => paths.isContained(configuration.folder));
                        const building = contained.filter(({ member, configuration }) => configuration.tidy.length === 0 && member.targets.length + member.artifacts.length > 0).toSorted((left, right) => Number(right.test !== undefined) - Number(left.test !== undefined));
                        const linted = contained.filter(({ member, configuration }) => configuration.tidy.length > 0 && configuration.tidy.every(({ fixesDir }) => fixesDir === undefined) && configuration.tidy.some(({ language }) => member.languages.includes(language)));
                        const fixing = contained.filter(({ member, configuration }) => configuration.tidy.some(({ fixesDir, language }) => fixesDir !== undefined && member.languages.includes(language)));
                        const tested = contained.flatMap((row) => Array.fromNullishOr(row.test).map((preset) => ({ ...row, preset })));
                        const benchmarking = building.filter(({ member, configuration }) => member.executables.length > 0 && configuration.buildType === 'Release');
                        const installing = building.filter(({ member }) => member.install);
                        const covered = Array.dedupe(tested.flatMap(({ configuration, member }) => configuration.members.filter((other) => other.tested && other.targets.length > 0 && other.directory !== member.directory && paths.ancestors(other.directory).includes(member.directory)).map(Struct.get('name'))));
                        const packing = Array.dedupeWith(
                            building.flatMap((row) => Array.fromNullishOr(row.member.packed ? row.configuration.package : undefined).map((preset) => ({ ...row, preset }))),
                            (left, right) => left.preset === right.preset,
                        );
                        const manifests = Array.dedupeWith(
                            configurations.flatMap(({ vcpkg }) => Option.toArray(vcpkg)).filter(({ manifest }) => findProjectForPath(manifest, roots) === root),
                            (left, right) => left.manifest === right.manifest,
                        );
                        const programs = Array.dedupe(linted.flatMap(({ configuration }) => configuration.tidy.flatMap(({ launcher }) => launcher.split(';', 1)))).filter((program) => !posix.isAbsolute(program));
                        const owned = (selected: readonly { readonly inputs: readonly string[] }[]) => Array.dedupe([...presetFiles, ...selected.flatMap(Struct.get('inputs'))]).filter((at) => !paths.ancestors(at).includes(root) && at !== root);
                        const configuring = root === tree && configures.length > 0;
                        const configuredInputs = [...Array.dedupe([...presetFiles.map((at) => paths.fileset(at)), ...configurations.flatMap(({ inputs, globs }) => [...inputs.map((at) => paths.fileset(at)), ...globs.map((glob) => posix.join('{workspaceRoot}', glob))])]), ...host];
                        const versioned = packing.some(({ member }) => member.versioned);
                        const targets = [
                            ...emit(building, (held) => [
                                {
                                    verb: 'build',
                                    target: {
                                        executor: cmake,
                                        parallelism: false,
                                        cache: true,
                                        ...configured(held, ({ builtStep, member }) => ({ tree, presets: [builtStep], outputs: member.artifacts.map((at) => paths.fileset(at)) })),
                                        inputs: hashed(owned(held)),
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
                                        configurations: { ...Record.fromIterableWith(planned, (plan) => [plan.name, { presets: [{ configure: plan.configure }] }] as const), ...families },
                                        metadata: describe(`Configures CMake preset trees of ${name} and records File API replies`, 'cmake --help', '--fresh'),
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
                                        options: { tree, presets: held.map(({ configuration }) => configuration.step) },
                                        configurations: Record.fromIterableWith(held, ({ configuration }) => [configuration.name, { presets: [configuration.step] }] as const),
                                        cache: true,
                                        inputs: [...hashed(owned(held), ...held.flatMap(Struct.get('tidyFiles'))), ...programs.map((program) => ({ runtime: `${quoteShellArg(program)} --version` }))],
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
                                        options: { tree, presets: held.map(({ configuration }) => configuration.step), applyFixes: true },
                                        configurations: Record.fromIterableWith(held, ({ configuration }) => [configuration.name, { presets: [configuration.step] }] as const),
                                        inputs: hashed(owned(held), ...held.flatMap(Struct.get('tidyFiles'))),
                                        metadata: describe(`Applies clang-tidy fixes exported by CMake fix presets to ${name}`, 'clang-apply-replacements --help', '--ignore-insert-conflict'),
                                    },
                                },
                            ]),
                            ...emit(tested, (held) => [
                                {
                                    verb: 'test',
                                    target: {
                                        executor: cmake,
                                        parallelism: false,
                                        cache: true,
                                        ...configured(held, ({ preset, member, configuration }) => ({ tree, presets: [{ configure: configuration.configure }], commands: [['ctest', '--preset', preset, '--test-dir', locate(tree, member.directory)]] })),
                                        dependsOn: [`^${buildTarget}`, ...(building.length > 0 ? [buildTarget] : []), ...emit(covered, () => [{ projects: covered, target: buildTarget }])],
                                        inputs: [...hashed(owned(held)), ...emit(covered, () => [{ input: 'default', projects: covered }])],
                                        metadata: describe(`Runs CTest suites of ${name}`, 'ctest --help', '--output-on-failure'),
                                    },
                                },
                            ]),
                            ...emit(benchmarking, (held) => {
                                const base = configured(held, ({ builtStep, member }) => {
                                    const outputDir = options.outputPath === undefined ? posix.join(member.directory, 'bench') : posix.join(context.resolveOutput(options.outputPath, root, name), 'bench');
                                    const baselinesDir = options.baselinesPath === undefined ? undefined : context.resolveOutput(options.baselinesPath, root, name);
                                    return {
                                        tree,
                                        presets: [builtStep],
                                        executables: member.executables,
                                        outputDir,
                                        ...(baselinesDir !== undefined && { baselinesDir }),
                                    };
                                });
                                return [
                                    {
                                        verb: 'bench',
                                        standalone: true,
                                        target: {
                                            executor: context.executor('bench'),
                                            parallelism: false,
                                            cache: false,
                                            ...base,
                                            configurations: { ...base.configurations, update: { updateBaseline: true } },
                                            inputs: hashed(owned(held)),
                                            metadata: describe(`Runs Release Google Benchmark executables of ${name} with Mann-Whitney U-test regression gating`, 'cmake --build', '--updateBaseline'),
                                        },
                                    },
                                ];
                            }),
                            ...emit(installing, (held) => [
                                {
                                    verb: 'install',
                                    target: {
                                        executor: cmake,
                                        parallelism: false,
                                        ...configured(held, ({ member, configuration }) => ({ tree, presets: [{ configure: configuration.configure }], commands: [['cmake', '--install', locate(tree, member.directory)]] })),
                                        dependsOn: [buildTarget],
                                        inputs: hashed(owned(held)),
                                        metadata: describe(`Installs ${name} under the install prefix of its configure preset or a --prefix argument`, 'cmake --install', '--prefix', 'stage'),
                                    },
                                },
                            ]),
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
                                            return { tree, presets: [builtStep], commands: [['cmake', '-E', 'rm', '-rf', locate(tree, archives)], packed], outputs: [paths.fileset(archives)] };
                                        }),
                                        inputs: hashed(owned(held)),
                                        metadata: describe(`Packages ${name} with CPack`, 'cpack --help', '--verbose'),
                                    },
                                },
                            ]),
                            ...emit(manifests, (held) => [
                                context.upgrade('vcpkg', {
                                    options: {
                                        cwd: root,
                                        commands: Array.map(held, ({ manifest, installed }) => {
                                            const apply = Array.make('vcpkg', 'x-update-baseline', `--x-manifest-root=${locate(root, posix.dirname(manifest))}`, `--x-install-root=${locate(root, installed)}`, '--x-wait-for-lock');
                                            return { apply, preview: [...apply, '--dry-run', '--quiet'] };
                                        }),
                                    },
                                    inputs: held.map(({ manifest }) => paths.fileset(posix.dirname(manifest), '{vcpkg,vcpkg-configuration}.json')),
                                    description: `Moves the baselines of ${held.map(Struct.get('manifest')).join(', ')} to the newest commit of each registry`,
                                    help: 'vcpkg help x-update-baseline',
                                }),
                            ]),
                        ];
                        const active = [...building, ...linted, ...fixing, ...tested];
                        const governed = active.length > 0 ? active : rows;
                        const governing = configuring ? configures : governed.map(({ configuration }) => configuration.configure);
                        const platforms = Option.all(governing.map((preset) => presets.platforms(preset))).pipe(
                            Option.map((sets) => sets.flat()),
                            Option.filter(Array.isReadonlyArrayNonEmpty<typeof Platform.Type>),
                            Option.getOrUndefined,
                        );
                        const cleaned = Array.dedupe([...(configuring ? readings.map(Struct.get('folder')) : []), ...manifests.map(Struct.get('installed'))]).filter(paths.isContained);
                        const cached = configuring ? Array.dedupe(readings.flatMap(Struct.get('cachePatterns'))) : [];
                        const project = {
                            name,
                            ...(platforms !== undefined && { metadata: { platforms } }),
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
                        return [root, Option.liftPredicate(project, () => rows.some(({ member }) => member.hasAbstractTargets) || targets.length > 0)] as const;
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
                        sources: Array.dedupe([...presets.tracked, listFile, ...readings.flatMap(Struct.get('inputs')), ...recorded.filter(paths.isContained)]),
                        listings: Array.dedupe(readings.flatMap(Struct.get('listed'))),
                        installed: Array.dedupe([
                            ...Array.difference(Array.dedupe([presets.user, ...presetFiles]), presets.tracked).map((at) => join(workspaceRoot, at)),
                            ...configures.map((preset) => presets.record(preset)),
                            ...readings.flatMap(Struct.get('stamps')),
                            ...recorded.filter(Predicate.not(paths.isContained)).map((at) => join(workspaceRoot, at)),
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
