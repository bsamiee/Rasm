import { existsSync, type Stats, statSync } from 'node:fs';
import { basename, join, posix } from 'node:path';
import { platform } from 'node:process';
import { DependencyType, escapeGlob, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { findProjectForPath, quoteShellArg } from '@nx/devkit/internal';
import { Includes } from '@rasm/compilation/includes';
import { Plugin } from '@rasm/nx/plugin';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Predicate, Record, Schema, Struct } from 'effect';
import { CMakeLists } from '#/cmake-lists';

// --- [VALUES] --------------------------------------------------------------------------

const BUILDSYSTEM_FILES = ['**/{.cmake,CMakeFiles,Testing}/**', '**/{*.ninja,.ninja_*,CMakeCache.txt,compile_commands.json,cmake_install.cmake,CTestTestfile.cmake}'] as const;
const HEADERS = ['**', `{*{${[...Includes.headers].join(',')},.modulemap,.apinotes},metal_*}`] as const;

const METAL_ARCHIVE = 'target_metal_archive';
const TARGET_COMMANDS = new Set(['add_library', 'add_executable']);
const TARGET_EDITS = /^(?:target_\w+|set_target_properties|add_dependencies)$/v;
const TEST_COMMANDS = /^(?:add_test|\w+_(?:add|discover)_tests)$/v;
const TRAVERSAL_COMMANDS = new Set(['add_subdirectory', 'foreach', 'include']);
const COMPILE_ONLY = /^\$<(?:COMPILE_ONLY:|TARGET_PROPERTY:[^,>]+,HEADER_DIRS(?:_[^>]+)?>$)/v;

const DEFAULT_HOST_LINKS: Record.ReadonlyRecord<string, string> = { '^(?:-framework\\s+)?(?:Metal(?:FX)?|AppKit|UIKit)$|\\.app/Contents/+(?:Frameworks|MacOS)(?:/|$)': 'metal' };

const ARCHIVE_TIME = 946_684_800;
const UNBOUNDED = { concurrency: 'unbounded' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({
    outputPath: Schema.optionalKey(Schema.NonEmptyString),
    hostPackages: Schema.Record(Schema.NonEmptyString, Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    hostLinks: Schema.Record(Schema.NonEmptyString, Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed(DEFAULT_HOST_LINKS))),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const describe = (description: string, command: string, ...args: string[]) => ({ description, help: Plugin.help(command, ...args) });
const relativeFrom = (base: string, path: string) => posix.relative(base, path) || '.';
const linkedAtRuntime = (word: string) => !COMPILE_ONLY.test(word);
const referencesOf = (words: readonly string[]) => Array.dedupe(words.flatMap((word) => [word, ...word.split(/[\s",;<>]|(?<!:):(?!:)/v).filter(Boolean)]));
const when = <A, B>(selected: readonly A[], make: (rows: Array.NonEmptyReadonlyArray<A>) => B) => Array.match(selected, { onEmpty: Array.empty<B>, onNonEmpty: (rows) => [make(rows)] });

const configurationsOf = <R extends { readonly name: string }, O extends Record.ReadonlyRecord<string, unknown>>(rows: Array.NonEmptyReadonlyArray<R>, optionsOf: (row: R) => O) => {
    const entries = Array.map(rows, (row) => [row.name, optionsOf(row)] as const);
    const [[defaultConfiguration, options]] = entries;
    return { options, configurations: Record.fromEntries(entries), defaultConfiguration };
};

const inferProjects = Effect.fnUntraced(function* (entryFile: string, context: Plugin<typeof Options.Type>['Context'], cmakeLists: ReturnType<typeof CMakeLists.read>) {
    const { workspaceRoot, options, cores, parallel, glob, targetName } = context;
    const { CMakeTree } = yield* Effect.promise(() => import('#/cmake-tree'));
    const tree = posix.dirname(entryFile);
    const clangd = posix.join(tree, '.clangd');
    const presets = yield* new CMakeTree({ workspaceRoot, tree }).presets;

    // --- [PRESETS]

    const workflowsBySystem = Record.fromIterableWith(presets.platforms, (system) => [system, presets.workflows(system)]);
    const buildTrees = yield* Effect.forEach(
        Array.dedupe(Record.values(workflowsBySystem).flatMap((workflows) => workflows.map(Struct.get('configure')))),
        (configure) => Effect.map(Effect.all({ vcpkg: presets.vcpkg(configure), compileJobs: presets.compileJobs(configure) }, UNBOUNDED), (settings) => ({ ...settings, configure, folder: NxWorkspace.relativize(workspaceRoot, presets.binaryDir(configure)), tidy: presets.tidy(configure) })),
        UNBOUNDED,
    );
    const layouts = new Map(buildTrees.filter(({ folder }) => NxWorkspace.isContained(folder)).map((layout) => [layout.configure, layout] as const));
    const plansOf = (workflows: ReturnType<typeof presets.workflows>) =>
        workflows
            .flatMap((plan) => Array.fromNullishOr(layouts.get(plan.configure)).map((layout) => ({ ...plan, ...layout })))
            .map((plan) => ({ ...plan, step: { configure: plan.configure, build: plan.build === undefined ? [relativeFrom(tree, plan.folder)] : ['--preset', plan.build] }, jobs: Math.min(cores, plan.compileJobs ?? cores, presets.buildJobs(plan.build) ?? cores) }));

    // --- [MEMBERS]

    const ports = Array.dedupeWith(
        buildTrees.flatMap(({ vcpkg }) => vcpkg.ports),
        (one, other) => one.root === other.root,
    );
    const lists = `**/${CMakeLists.filename}`;
    const tracked = new Set((yield* glob([lists])).flat());
    const members = cmakeLists.members.filter((member) => tracked.has(member.file));
    const top = members.find(({ root }) => root === tree);
    const title = top === undefined || top.name === posix.basename(tree) ? basename(join(workspaceRoot, tree)).toLowerCase() : top.name;
    const roots = new Map([tree, ...members.map(Struct.get('root')), ...ports.map(Struct.get('root'))].map((root) => [root, root] as const));
    const owner = (folder: string) => findProjectForPath(folder, roots) ?? tree;
    const systems = (conditions: readonly (readonly string[])[]) => presets.platforms.filter((system) => conditions.every((condition) => CMakeLists.supports(system, condition)));
    const rootsByName = Record.fromIterableWith([...members, ...ports], ({ name, root }) => [name, root]);
    const definers = new Map([...cmakeLists.functions].filter(([, { file }]) => posix.dirname(file) !== tree && posix.basename(file) === CMakeLists.filename).map(([name, { file }]) => [name, posix.dirname(file)] as const));
    const required = ports.flatMap(({ root, dependencies }) => dependencies.flatMap((name) => Array.fromNullishOr(rootsByName[name])).map((target): RawProjectGraphDependency => ({ source: root, target, type: DependencyType.implicit })));
    const ancestors = new Set([...roots.keys()].flatMap(NxWorkspace.ancestors));

    // --- [INPUTS]

    const filesets = (files: readonly string[]) =>
        Array.dedupe(files.filter(NxWorkspace.isContained))
            .toSorted()
            .map((path) => NxWorkspace.fileset(path));
    const treeInputs = [...presets.inputs, ...filesets(cmakeLists.shared), context.platformInput];
    const toolchains = (selected: readonly ReturnType<typeof plansOf>[number][]) => filesets(selected.flatMap(({ vcpkg }) => vcpkg.sources));
    const hosts = [...Record.collect(options.hostPackages, (namespace, name) => ({ name, regex: new RegExp(`^${RegExp.escape(namespace)}::`, 'u') })), ...Record.collect(options.hostLinks, (pattern, name) => ({ name, regex: new RegExp(pattern, 'u') })), { name: 'gpu', regex: /^(?:CUDA|OpenCL|OpenGL|Vulkan)::/v }];
    const hostOf = (words: readonly string[]) => hosts.find(({ regex }) => words.some((word) => regex.test(word)))?.name;
    const buildWeight = (rows: readonly { readonly jobs: number }[]) => rows.reduce((peak, { jobs }) => Math.max(peak, jobs), 1);
    const rowOf = (verb: string, target: TargetConfiguration, extra?: Pick<Plugin['TargetRow'], 'merge' | 'variant' | 'randomSeed' | 'release' | 'systems' | 'local'>) => ({ verb, ...extra, target: { executor: context.executor('cmake'), ...target } });
    const configureOnly = ({ configure }: { readonly configure: string }) => ({ tree, steps: [{ configure }] });
    const defaults = context.nxJsonConfiguration.namedInputs?.['default'] ?? ['{projectRoot}/**/*', '!{projectRoot}/**/*.md'];

    // --- [SYSTEMS]

    const files = new Map<string, Stats | undefined>();
    const inferPlatform = (system: NodeJS.Platform) => {
        const visible = workflowsBySystem[system] ?? [];
        const plans = plansOf(visible);
        const compiling = plans.filter(({ tidy }) => tidy.length === 0);
        const releases = compiling.filter(({ configure }) => presets.cacheVariable(configure, 'CMAKE_BUILD_TYPE') === 'Release');
        const benchmarkPlans = Array.dedupe([...releases, ...compiling]);
        const packagePlans = compiling.flatMap((plan) => Array.fromNullishOr(plan.package).map((archive) => ({ ...plan, archive })));
        const testPlans = compiling.flatMap((plan) => Array.fromNullishOr(plan.test).map((test) => ({ ...plan, test })));
        const applying = plans.filter(({ tidy }) => tidy.some(({ fixes }) => fixes));
        const linting = Array.difference(plans, [...compiling, ...applying]);
        const active = (call: (typeof cmakeLists.calls)[number]) => call.conditions.every((condition) => CMakeLists.supports(system, condition));
        const directives = cmakeLists.calls.filter((call) => !call.callers.includes(METAL_ARCHIVE) && active(call));
        const pipelines = Array.groupBy(
            directives.filter(({ name }) => name === METAL_ARCHIVE),
            ({ folder }) => owner(folder),
        );
        const declarations = directives
            .filter(({ name }) => name !== METAL_ARCHIVE)
            .map((call) => {
                const [first = '', ...rest] = call.words;
                const references = referencesOf(rest);
                return { ...call, first, references, runtime: rest.every(linkedAtRuntime) ? references : referencesOf(rest.filter(linkedAtRuntime)), root: owner(call.folder) };
            });
        const calls = Array.groupBy(declarations, Struct.get('root'));
        const suites = new Set(declarations.filter(({ name }) => TEST_COMMANDS.test(name)).map(Struct.get('root')));
        const shaderRoots = new Set(declarations.filter(({ words }) => words.some((word) => word.endsWith('.metal'))).map(Struct.get('root')));
        const presetRoots = new Set(declarations.filter(({ name }) => name === 'target_presets' || name === 'target_listing').map(Struct.get('root')));
        const included = cmakeLists.projectIncludeCalls.filter(active);
        const versioned = new Set(declarations.filter(({ name, words }) => name === 'project' && words.includes('VERSION')).map(Struct.get('root')));
        const keyed = ({ root, first }: (typeof declarations)[number]) => (first.includes('$') ? `${root} ${first}` : first);
        const callsByTarget = Array.groupBy(
            declarations.filter(({ name }) => name !== 'project'),
            keyed,
        );
        const targets = Record.map(
            Array.groupBy(
                declarations.filter(({ name }) => TARGET_COMMANDS.has(name)),
                keyed,
            ),
            (group, target) => {
                const [{ root }] = group;
                const edits = (callsByTarget[target] ?? []).filter((call) => call.root === root || TARGET_EDITS.test(call.name));
                return { root, executable: group.some(({ name }) => name === 'add_executable'), words: Array.dedupe(edits.flatMap(Struct.get('runtime'))), edits };
            },
        );
        const targetOf = (name: string) => {
            const [namespace = '', local, extra] = name.split('::');
            return targets[name] ?? (extra === undefined && local !== undefined && targets[local]?.root === rootsByName[namespace] ? targets[local] : undefined);
        };
        const declared = Record.values(targets);
        const byRoot = Array.groupBy(declared, Struct.get('root'));
        const { reachable } = Traversal(
            declared,
            declared.flatMap((target) => target.words.flatMap((word) => Array.fromNullishOr(targetOf(word))).map((linked) => [target, linked] as const)),
        );
        const linking = members.flatMap(({ root, file }) => {
            const linked = (words: readonly string[]) => Array.dedupe(words.flatMap((name) => Array.fromNullishOr(targetOf(name)?.root ?? rootsByName[name] ?? definers.get(name.toLowerCase())))).filter((target) => target !== root && roots.has(target));
            const own = linked((calls[root] ?? []).flatMap(({ name, first, references }) => (TRAVERSAL_COMMANDS.has(name) ? [] : [name, first, ...references])));
            const elsewhere = linked((byRoot[root] ?? []).flatMap(Struct.get('edits')).flatMap(Struct.get('references')));
            return [...own.map((target): RawProjectGraphDependency => ({ source: root, target, type: DependencyType.static, sourceFile: file })), ...Array.difference(elsewhere, own).map((target): RawProjectGraphDependency => ({ source: root, target, type: DependencyType.implicit }))];
        });
        const edges = [...required, ...linking];
        const dependenciesByRoot = Record.map(Array.groupBy(edges, Struct.get('source')), (group) => group.map(Struct.get('target')));
        const externalInputs = ({ file, name, words, folder }: (typeof cmakeLists.calls)[number]) => {
            const [first = ''] = words;
            const pattern = name === 'file' && (first === 'GLOB' || first === 'GLOB_RECURSE');
            const modules = name === 'find_package' ? cmakeLists.modulePath.map((directory) => posix.join(directory, `Find${first}.cmake`)).filter((path) => existsSync(join(workspaceRoot, path))) : [];
            const paths = name === 'list' || name === 'string' ? [] : words.filter((word) => word.includes('/') && !word.includes('$') && !word.includes('\\') && !word.startsWith('-')).map((word) => CMakeLists.resolveFolder(word, folder));
            const root = owner(folder);
            const external = (path: string) => !roots.has(path) && !ancestors.has(path) && (root === tree || owner(path) !== root) && NxWorkspace.isWorkspacePath(path);
            const source = (path: string) => {
                const mode = files.getOrInsertComputed(path, (input) => statSync(join(workspaceRoot, input), { throwIfNoEntry: false }));
                const directory = mode?.isDirectory() === true && name !== 'set' ? NxWorkspace.filesIn(path) : [];
                return mode?.isFile() === true ? [NxWorkspace.fileset(path)] : directory;
            };
            const expression = (path: string) => NxWorkspace.fileset('.', first === 'GLOB_RECURSE' ? posix.join(posix.dirname(path), '**', posix.basename(path)) : path);
            const inputs = paths.filter(external);
            return [...filesets([file, ...modules]), ...(pattern ? inputs.map(expression) : inputs.flatMap(source))];
        };
        const common = Array.difference(Array.dedupe(included.flatMap(externalInputs)), filesets(cmakeLists.shared));
        const elsewhere = Record.map(calls, (group) => Array.dedupe(group.flatMap(externalInputs)));

        const installs = new Set(members.filter(({ root }) => (versioned.has(root) ? [...(calls[root] ?? []), ...included] : (calls[root] ?? [])).some(({ name }) => name === 'install')).map(Struct.get('root')));
        const installable = Traversal.from(
            [...installs].filter((root) => byRoot[root]?.some(Struct.get('executable')) === true),
            (root) => (dependenciesByRoot[root] ?? []).filter((dependency) => installs.has(dependency)),
        );

        return {
            linking: Array.groupBy(linking, Struct.get('source')),
            projectOf: (member: (typeof members)[number]) => {
                const { root, binaryDir } = member;
                const name = root === tree ? title : member.name;
                const ownCalls = calls[root] ?? [];
                const mine = byRoot[root] ?? [];
                const linked = mine.filter(Struct.get('executable')).map((target) => reachable([target]).flatMap(Struct.get('words')));
                const includesPack = (commands: typeof cmakeLists.calls) => commands.some(({ name: command, words: [module] }) => command === 'include' && module === 'CPack');
                const reached = Traversal.from([root], (projectRoot) => dependenciesByRoot[projectRoot] ?? []);
                const host = hostOf(linked.flat());
                const benched = linked.some((words) => words.some((word) => CMakeTree.benchmarkTargets.has(word)));
                const testedMembers = members.filter(({ root: memberRoot, enclosingRoots }) => enclosingRoots.includes(root) && suites.has(memberRoot));
                const testCalls = [root, ...testedMembers.map(Struct.get('root'))].flatMap((projectRoot) => calls[projectRoot] ?? []);
                const directory = (folder: string) => posix.join(folder, binaryDir);
                const configurations = benched ? benchmarkPlans : compiling;
                const external = Array.dedupe([...common, ...reached.flatMap((from) => elsewhere[from] ?? [])]);
                const shaders = platform === 'darwin' && reached.some((projectRoot) => shaderRoots.has(projectRoot)) ? [{ runtime: 'xcrun --sdk macosx --show-sdk-build-version && xcrun --sdk macosx metal --version | head -n 1' }, ...Includes.environment.map((env) => ({ env }))] : [];
                const memberInputs = [...treeInputs, ...external, ...shaders];
                const scopedInputs = (workflows: readonly (typeof plans)[number][]) => ['default', '^default', ...toolchains(workflows)];
                const outputAt = (folder: string, fallback: string, part: string) => (options.outputPath === undefined ? posix.join(directory(folder), fallback) : posix.join(context.resolveOutput(options.outputPath, root, name), part));
                const buildable = ownCalls.some(({ name: command, words: [, kind = ''] }) => command === 'add_executable' || command === 'add_custom_target' || (command === 'add_library' && !['ALIAS', 'IMPORTED', 'INTERFACE'].includes(kind)));
                const packed = includesPack(ownCalls) || (versioned.has(root) && includesPack(included)) ? packagePlans : [];
                const libraries = system === 'darwin' ? Array.dedupe((pipelines[root] ?? []).flatMap(({ words }) => words.slice(0, 1))) : [];
                const captures = libraries.map((library) => `${library}_capture`);
                const archiveTargets = libraries.map((library) => `${library}_archive`);
                const exclude = [...captures, ...archiveTargets];
                const buildStep = (step: (typeof plans)[number]['step']) => (exclude.length === 0 ? step : { ...step, exclude });
                const buildOptions = ({ step }: (typeof plans)[number]) => ({ tree, steps: [buildStep(step)] });
                const listings = presetRoots.has(root);
                const shared = ownCalls.some(({ name: command, words: [, kind] }) => command === 'add_library' && kind === 'SHARED');
                const stagedSubdirs = options.outputPath === undefined ? [...(packed.length > 0 ? ['packages/**'] : []), ...(benched && releases.length > 0 ? ['bench/**'] : [])] : [];
                const nested = members.filter((each) => NxWorkspace.ancestors(each.binaryDir).includes(binaryDir)).map((each) => `${escapeGlob(posix.relative(binaryDir, each.binaryDir))}/**`);
                const tidy = (verb: string, selected: typeof plans, target: Pick<TargetConfiguration, 'cache' | 'metadata' | 'parallelism'>) =>
                    when(mine.length === 0 ? [] : selected, (workflows) => {
                        const launched = workflows.flatMap(Struct.get('tidy'));
                        const configs = Array.dedupe(launched.map(Struct.get('config')));
                        const discovered = configs.includes(undefined);
                        return rowOf(
                            verb,
                            {
                                ...target,
                                weight: buildWeight(workflows),
                                ...configurationsOf(workflows, buildOptions),
                                inputs: [
                                    'default',
                                    ...toolchains(workflows),
                                    ...Array.dedupe(workflows.flatMap(({ configure }) => presets.environmentInputs('configure', configure))),
                                    ...reached
                                        .filter((projectRoot) => projectRoot !== root && projectRoot !== tree)
                                        .toSorted()
                                        .flatMap((projectRoot) => (ports.some((port) => port.root === projectRoot) ? [NxWorkspace.fileset(projectRoot, '**/*')] : [NxWorkspace.fileset(projectRoot, ...HEADERS), ...(presetRoots.has(projectRoot) ? [NxWorkspace.fileset(projectRoot, '**/*.{jq,json}')] : [])])),
                                    ...configs
                                        .filter(Predicate.isNotUndefined)
                                        .filter(NxWorkspace.isContained)
                                        .map((config) => ({ fileset: NxWorkspace.fileset(config), includeIgnored: true })),
                                    ...(discovered ? [...NxWorkspace.ancestors(root).map((folder) => NxWorkspace.fileset(folder, '.clang-tidy')), NxWorkspace.fileset(root, '**', '.clang-tidy')] : ['!{projectRoot}/**/.clang-tidy', '!{workspaceRoot}/**/.clang-tidy']),
                                    ...Array.dedupe(launched.map(({ tool }) => tool.map(quoteShellArg).join(' '))).map((command) => ({ runtime: `${command} --version` })),
                                ],
                            },
                            { merge: root === tree },
                        );
                    });
                const rows = [
                    ...when(buildable ? configurations : [], (workflows) =>
                        rowOf('build', {
                            weight: buildWeight(workflows),
                            cache: true,
                            dependsOn: [`^${targetName('build')}`],
                            ...configurationsOf(workflows, (plan) => ({
                                ...buildOptions(plan),
                                outputs: Array.match(presets.outputs(plan.configure).filter(NxWorkspace.isContained), {
                                    onEmpty: () => [posix.join(escapeGlob(directory(plan.folder)), '**/*'), ...[...BUILDSYSTEM_FILES, ...nested, ...stagedSubdirs, ...(libraries.length > 0 ? ['*.mtl4archive'] : [])].map((pattern) => `!${posix.join(escapeGlob(directory(plan.folder)), pattern)}`)],
                                    onNonEmpty: (outputs) => [
                                        ...outputs.flatMap((output) => {
                                            const path = posix.join(escapeGlob(output), name);
                                            return libraries.length === 0 ? [path] : [posix.join(path, '**/*'), `!${posix.join(path, '*.mtl4archive')}`];
                                        }),
                                        ...(listings ? [posix.join(escapeGlob(directory(plan.folder)), '*-listing/**/*.h')] : []),
                                        ...(shared ? [posix.join(escapeGlob(plan.folder), 'interface', escapeGlob(name), 'include')] : []),
                                    ],
                                }),
                            })),
                            inputs: scopedInputs(workflows),
                            metadata: describe(`Builds ${name} targets with CMake`, 'cmake --build', '--verbose'),
                        }),
                    ),
                    ...tidy('check', linting, { cache: true, metadata: describe(`Checks ${name} with clang-tidy through CMake lint presets`, 'cmake --build', '--verbose') }),
                    ...tidy('fix', applying, { parallelism: false, metadata: describe(`Applies clang-tidy fixes exported by CMake fix presets to ${name}`, 'clang-apply-replacements --help', '--ignore-insert-conflict') }),
                    ...when(suites.has(root) ? testPlans : [], (workflows) =>
                        rowOf(
                            host === undefined ? 'test' : 'test-host',
                            {
                                weight: workflows.reduce((peak, { test }) => Math.max(peak, presets.testJobs(test) ?? cores), 1),
                                cache: host === undefined && hostOf(testCalls.flatMap(({ name: command, first, runtime }) => (command === 'project' ? [] : [first, ...runtime]))) === undefined,
                                ...configurationsOf(workflows, ({ test, folder, configure }) => ({ tree, steps: [{ configure }], commands: [['ctest', '--preset', test, '--test-dir', relativeFrom(tree, directory(folder))]] })),
                                dependsOn: [...(buildable ? [targetName('build')] : []), `^${targetName('build')}`, ...(testedMembers.length > 0 ? [{ projects: testedMembers.map(Struct.get('name')), target: targetName('build') }] : [])],
                                inputs: [...scopedInputs(workflows), ...Array.dedupe(workflows.flatMap(({ test }) => presets.environmentInputs('test', test))), ...(testedMembers.length > 0 ? [{ input: 'default', projects: testedMembers.map(Struct.get('name')) }] : [])],
                                metadata: describe(`Runs ${host === undefined ? '' : `${host} host `}CTest suites of ${name}`, 'ctest --help', '--output-on-failure'),
                            },
                            testCalls.some((call) => call.name === 'catch_discover_tests') ? { randomSeed: { environment: 'TEST_RANDOM_SEED' } } : undefined,
                        ),
                    ),
                    ...when(benched ? releases : [], (workflows) =>
                        Plugin.bench(context, {
                            weight: buildWeight(workflows),
                            ...configurationsOf(workflows, ({ configure, folder }) => ({ tree, preset: configure, outputPath: outputAt(folder, 'bench', 'bench') })),
                            dependsOn: [targetName('build'), `^${targetName('build')}`],
                            inputs: scopedInputs(workflows),
                            description: `Runs Release Google Benchmark executables of ${name} and of its merge base in interleaved rounds and compares them`,
                            help: 'cmake --build',
                        }),
                    ),
                    ...when(installable.includes(root) ? configurations : [], (workflows) => {
                        const prerequisites = members.filter(({ root: memberRoot }) => installs.has(memberRoot) && dependenciesByRoot[root]?.includes(memberRoot) === true).map(Struct.get('name'));
                        return rowOf(
                            'install',
                            {
                                executor: context.executor('install'),
                                weight: 1,
                                cache: false,
                                ...configurationsOf(workflows, ({ step }) => ({ tree, step: buildStep(step) })),
                                dependsOn: [...(buildable ? [targetName('build')] : []), ...(prerequisites.length > 0 ? [{ projects: prerequisites, target: targetName('install'), params: 'forward' as const }] : [])],
                                inputs: scopedInputs(workflows),
                                metadata: describe(`Installs ${name} under the install prefix of its configure preset or a --prefix argument`, 'cmake --install', '--prefix', 'stage'),
                            },
                            { local: true },
                        );
                    }),
                    ...when(libraries.length > 0 ? packed : [], (workflows) => {
                        const [{ step }] = workflows;
                        const steps = workflows.map((plan) => ({ ...plan.step, targets: archiveTargets }));
                        const outputs = workflows.flatMap(({ configure, folder }) => {
                            const [output] = presets.outputs(configure, ['RUNTIME']);
                            return libraries.map((library) => NxWorkspace.fileset(output === undefined ? directory(folder) : posix.join(output, name), `${library}.mtl4archive`));
                        });
                        return [
                            rowOf('capture', { cache: false, options: { tree, steps: [{ ...step, targets: captures }] }, metadata: describe(`Captures Metal pipeline scripts for ${name}`, 'cmake --build') }),
                            rowOf('archive', { cache: true, options: { tree, steps: [{ ...step, targets: [] }], outputs: [] }, configurations: { release: { steps, outputs } }, inputs: scopedInputs(workflows), metadata: describe(`Compiles Metal pipeline archives for releases of ${name}`, 'cmake --build') }),
                        ];
                    }).flat(),
                    ...when(packed, (workflows) => {
                        const packageOptions = (plan: (typeof workflows)[number]) => {
                            const { archive, folder } = plan;
                            const archives = outputAt(folder, 'packages', 'cpack');
                            const built = relativeFrom(folder, directory(folder));
                            return {
                                ...buildOptions(plan),
                                commands: [
                                    ['cmake', '-E', 'rm', '-rf', relativeFrom(tree, archives)],
                                    ['cmake', '-E', 'env', `SOURCE_DATE_EPOCH=${ARCHIVE_TIME}`, 'cpack', '--preset', archive, '--config', posix.join(built, 'CPackConfig.cmake'), '-B', built, '-D', `CPACK_OUTPUT_FILE_PREFIX=${relativeFrom(folder, archives)}`],
                                ],
                                outputs: [NxWorkspace.fileset(archives)],
                            };
                        };
                        return rowOf(
                            'pack',
                            {
                                weight: buildWeight(workflows),
                                cache: true,
                                ...(workflows.length === 1 ? { options: packageOptions(workflows[0]) } : configurationsOf(workflows, packageOptions)),
                                inputs: [...scopedInputs(workflows), ...(libraries.length > 0 ? [{ dependentTasksOutputFiles: '**/*.mtl4archive' }] : [])],
                                ...(libraries.length > 0 && { dependsOn: [targetName('archive')] }),
                                metadata: describe(`Packages ${name} with CPack`, 'cpack --help', '--verbose'),
                            },
                            versioned.has(root) ? { release: true, systems: [system] } : undefined,
                        );
                    }),
                ];
                const pictures = ownCalls.some(({ name: command, first }) => command === 'add_custom_target' && first === `${name}_pictures`);
                return { name, host, memberInputs, rows, pictures };
            },
            portRows: (name: string, manifest: string) =>
                when(
                    compiling.filter(({ vcpkg }) => vcpkg.selected.includes(name)),
                    (workflows) =>
                        rowOf('build', {
                            weight: buildWeight(workflows),
                            ...configurationsOf(workflows, configureOnly),
                            inputs: ['default', '^default', ...treeInputs, ...toolchains(workflows), ...filesets([manifest])],
                            metadata: describe(`Installs vcpkg port ${name} by configuring a CMake tree with cmake --preset`, 'cmake --help'),
                        }),
                ),
            configure: when(visible, (workflows) =>
                rowOf('configure', { weight: cores, inputs: ['default', ...treeInputs, ...filesets(cmakeLists.files), ...toolchains(plans)], ...configurationsOf(workflows, configureOnly), metadata: describe(`Configures one CMake preset tree of ${title}, as each task does for its own`, 'cmake --help') }),
            ),
            clangd: when(existsSync(join(workspaceRoot, clangd)) && members.every(({ conditions }) => conditions.every((condition) => CMakeLists.supports(system, condition))) ? linting : [], ([{ configure, folder }]) =>
                rowOf(
                    'check',
                    {
                        executor: context.executor('clangd'),
                        weight: parallel,
                        cache: true,
                        dependsOn: [{ target: targetName('configure'), configuration: configure }],
                        inputs: [
                            NxWorkspace.fileset(tree, ...HEADERS),
                            NxWorkspace.fileset(tree, '**/*.{c,cc,cpp,cxx,m,mm,cfg,jq,rsp,sh}'),
                            ...Array.dedupe([...shaderRoots, ...presetRoots]).map((root) => NxWorkspace.fileset(root, '**/*.{metal,json}')),
                            NxWorkspace.fileset(tree, '**/{.clangd,.clang-tidy,compile_flags.txt}'),
                            ...filesets(cmakeLists.files),
                            ...treeInputs,
                            ...toolchains(linting),
                            ...Includes.environment.map((env) => ({ env })),
                            { env: 'CLANGD_FLAGS' },
                            { runtime: 'clangd --version' },
                        ],
                        options: declared.length === 0 ? {} : { database: posix.join(folder, 'compile_commands.json') },
                        metadata: describe('Reports clangd diagnostics for C, C++ and Objective-C source and header files', 'clangd --help'),
                    },
                    { merge: true, variant: 'clangd' },
                ),
            ),
        };
    };

    // --- [GRAPH]

    const views = new Map<NodeJS.Platform, ReturnType<typeof inferPlatform>>();
    const inferenceOf = (system: NodeJS.Platform) => views.getOrInsertComputed(system, inferPlatform);
    const platformRows = (platforms: typeof presets.platforms, select: (view: ReturnType<typeof inferPlatform>, system: NodeJS.Platform) => readonly Plugin['TargetRow'][]) => platforms.flatMap((system) => select(inferenceOf(system), system).map((row) => ({ ...row, platforms: [system] })));
    const inferred = members.map((member) => {
        const platforms = systems(member.conditions);
        const preferred = platforms.find((system) => system === platform) ?? platforms[0] ?? platform;
        const { linking, projectOf } = inferenceOf(preferred);
        const project = projectOf(member);
        const { name, host, memberInputs, pictures } = project;
        const rows = platformRows(platforms, (view, system) => (system === preferred ? project : view.projectOf(member)).rows);
        return {
            root: member.root,
            edges: linking[member.root] ?? [],
            project: { name, metadata: { platforms, ...(host !== undefined && { host }), ...(pictures && { pictures }) }, ...(rows.some(({ release }) => release === true) && { release: {} }), namedInputs: { default: [...defaults, ...memberInputs] }, targets: rows },
        };
    });
    const released = new Map(inferred.filter(({ project }) => project.release !== undefined).map(({ root, project }) => [root, project.name] as const));
    const links = inferred.flatMap(({ edges }) => edges.map(({ source, target }) => [source, target] as const));
    const { reachable } = Traversal([...released.keys()], links);
    const foundations = new Map([...released].filter(([root]) => reachable([root]).length === 1 && reachable([root], 'incoming').length > 1));
    const projects = Record.fromIterableWith(inferred, ({ root, project }) => [root, { ...project, tags: reachable([root]).flatMap((each) => Array.fromNullishOr(foundations.get(each))) }]);
    const disposable = [...buildTrees.map(Struct.get('folder')), ...buildTrees.flatMap(({ vcpkg }) => vcpkg.caches)].filter((folder) => NxWorkspace.isContained(folder) && !NxWorkspace.ancestorsOrSelf(tree).includes(folder));
    const manifests = Array.dedupeWith(
        buildTrees.flatMap(({ vcpkg }) => vcpkg.manifests.map((manifest) => ({ manifest, installed: vcpkg.installed }))),
        (one, other) => one.manifest === other.manifest,
    ).filter(({ manifest }) => NxWorkspace.isContained(manifest) && basename(manifest) === 'vcpkg.json');
    const workspaceRows = [
        ...platformRows(presets.platforms, (view) => [...view.configure, ...view.clangd]),
        ...when(manifests, (manifestRows) =>
            context.upgrade({
                options: {
                    cwd: tree,
                    commands: Array.map(manifestRows, ({ manifest, installed }) => {
                        const apply = Array.make('vcpkg', 'x-update-baseline', `--x-manifest-root=${relativeFrom(tree, posix.dirname(manifest))}`, `--x-install-root=${relativeFrom(tree, installed)}`, '--x-wait-for-lock', '--quiet');
                        return { apply, preview: [...apply, '--dry-run'] };
                    }),
                },
                inputs: manifestRows.map(({ manifest }) => NxWorkspace.fileset(posix.dirname(manifest), '{vcpkg,vcpkg-configuration}.json')),
                description: `Moves the baselines of ${manifestRows.map(Struct.get('manifest')).join(', ')} to the newest commit of each registry`,
                help: 'vcpkg help x-update-baseline',
            }),
        ),
    ];
    const treeProject = projects[tree] ?? { name: title, targets: [] };

    return {
        projects: {
            ...Record.fromIterableWith(ports, ({ name, root, manifest }) => {
                const platforms = systems(buildTrees.flatMap(({ vcpkg }) => Array.fromNullishOr(vcpkg.platforms[name])));
                return [root, { name, metadata: { platforms }, targets: platformRows(platforms, (view) => view.portRows(name, manifest)) }] as const;
            }),
            ...projects,
            [tree]: {
                ...(treeProject.targets.length === 0 ? { name: title } : treeProject),
                clean: {
                    cachePatterns: Array.dedupe(disposable)
                        .filter((folder, _, all) => !NxWorkspace.ancestors(folder).some((parent) => all.includes(parent)))
                        .map(escapeGlob),
                },
                targets: [...treeProject.targets, ...workspaceRows],
            },
        },
        sources: Array.dedupe([...cmakeLists.files, ...buildTrees.flatMap(({ vcpkg }) => vcpkg.sources), ...ports.map(Struct.get('manifest'))].filter(NxWorkspace.isContained)),
        listings: Array.dedupe([...cmakeLists.modulePath.map((folder) => `${escapeGlob(folder)}/*.cmake`), ...buildTrees.flatMap(({ vcpkg }) => vcpkg.overlays).map((folder) => `${escapeGlob(folder)}/*/{vcpkg.json,CONTROL}`), lists]),
        installed: [...presets.installed, join(workspaceRoot, clangd)],
        environment: presets.environment,
        edges: [...required, ...inferred.flatMap(Struct.get('edges'))],
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${CMakeLists.presetsFile}`,
    options: Options,
    technology: 'cpp',
    versionActions: true,
    dependencies: true,
    nodes: (_missed, context) => (file) => {
        const lists = posix.join(posix.dirname(file), CMakeLists.filename);
        const cmakeLists = CMakeLists.read(context.workspaceRoot, lists);
        return cmakeLists.files.length > 0 ? inferProjects(file, context, cmakeLists) : Effect.succeed({ sources: [file], installed: [join(context.workspaceRoot, lists)] });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
