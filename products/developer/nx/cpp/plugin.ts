import { basename, dirname, join, posix } from 'node:path';
import { platform } from 'node:process';
import { DependencyType, escapeGlob, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { findProjectForPath, getNamedInputs, quoteShellArg } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Option, Predicate, Record, Schema, Struct } from 'effect';
import { CMakeLists } from '#/cmake-lists';

// --- [VALUES] --------------------------------------------------------------------------

const HEADERS = ['**', '*.{h,hh,hpp,hxx,inc,inl,ipp,tpp,modulemap}'] as const;
const CONFIGURED = ['**/{.cmake,CMakeFiles,Testing}/**', '**/{*.ninja,.ninja_*,CMakeCache.txt,compile_commands.json,cmake_install.cmake,CTestTestfile.cmake}'] as const;
const FOLLOWING = new Set(['add_subdirectory', 'foreach', 'include']);
const DECLARING = new Set(['add_library', 'add_executable']);
const DEFAULT_HOST_PACKAGES: Record.ReadonlyRecord<string, string> = { Vulkan: 'gpu', CUDA: 'gpu', OpenCL: 'gpu', OpenGL: 'gpu' };
const DEFAULT_HOST_LINKS: Record.ReadonlyRecord<string, string> = { '^(?:-framework\\s+)?(?:Metal(?:FX)?|AppKit|UIKit)$|\\.metal$|\\.app/Contents/+(?:Frameworks|MacOS)(?:/|$)': 'metal' };
const REGISTERING = /^(?:add_test|\w+_(?:add|discover)_tests)$/v;
const UNBOUNDED = { concurrency: 'unbounded' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({
    outputPath: Schema.optionalKey(Schema.NonEmptyString),
    hostPackages: Schema.Record(Schema.NonEmptyString, Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    hostLinks: Schema.Record(Schema.NonEmptyString, Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed(DEFAULT_HOST_LINKS))),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const locate = (base: string, at: string) => posix.relative(base, at) || '.';
const when = <A, B>(selected: readonly A[], make: (held: Array.NonEmptyReadonlyArray<A>) => B) => Array.match(selected, { onEmpty: Array.empty<B>, onNonEmpty: (held) => [make(held)] });
const describe = (description: string, command: string, ...args: string[]) => ({ description, help: Plugin.help(command, ...args) });
const configured = <R extends { readonly name: string }, O extends Record.ReadonlyRecord<string, unknown>>(held: Array.NonEmptyReadonlyArray<R>, optionsOf: (row: R) => O) => ({
    options: optionsOf(held[0]),
    configurations: Record.fromIterableWith(held, (row) => [row.name, optionsOf(row)] as const),
    defaultConfiguration: held[0].name,
});

const analyzeTree = Effect.fnUntraced(function* (file: string, context: Plugin<typeof Options.Type>['Context'], stated: ReturnType<typeof CMakeLists.read>) {
    const { workspaceRoot, options, cores, glob, targetName } = context;
    const { CMakeTree } = yield* Effect.promise(() => import('#/cmake-tree'));
    const tree = posix.dirname(file);
    const presets = yield* new CMakeTree({ workspaceRoot, tree }).presets;

    // --- [PRESETS]

    const layouts = yield* Effect.forEach(presets.planned, (plan) => Effect.map(presets.ports(plan.configure), (vcpkg) => ({ ...plan, vcpkg, folder: NxWorkspace.relativize(workspaceRoot, presets.binaryDir(plan.configure)), tidy: presets.tidy(plan.configure) })), UNBOUNDED);
    const plans = layouts
        .filter(({ folder }) => NxWorkspace.isContained(folder))
        .map((plan) => ({ ...plan, step: { configure: plan.configure, build: plan.build === undefined ? [locate(tree, plan.folder)] : ['--preset', plan.build] }, jobs: Math.min(presets.compileJobs(plan.configure) ?? cores, presets.buildJobs(plan.build) ?? cores) }));
    const compiling = plans.filter(({ tidy }) => tidy.length === 0);
    const applying = plans.filter(({ tidy }) => tidy.some(({ fixes }) => fixes));
    const linting = Array.difference(plans, [...compiling, ...applying]);

    // --- [MEMBERS]

    const ports = Array.dedupeWith(
        layouts.flatMap(({ vcpkg }) => vcpkg.ports),
        (one, other) => one.root === other.root,
    );
    const members = Array.zip(stated.members, yield* glob(stated.members.map((member) => escapeGlob(member.file)))).flatMap(([member, tracked]) => (tracked.length === 0 ? [] : [member]));
    const top = members.find(({ root }) => root === tree);
    const title = top === undefined || top.name === posix.basename(tree) ? basename(dirname(join(workspaceRoot, file))).toLowerCase() : top.name;
    const roots = new Map([tree, ...members.map(Struct.get('root')), ...ports.map(Struct.get('root'))].map((root) => [root, root] as const));
    const owner = (folder: string) => findProjectForPath(folder, roots) ?? tree;
    const systems = (conditions: readonly (readonly string[])[]) => presets.platforms.filter((system) => conditions.every((condition) => CMakeLists.supports(system, condition)));
    const active = (call: (typeof stated.calls)[number]) => call.conditions.every((condition) => CMakeLists.supports(platform, condition));
    const declarations = stated.calls.filter(active).map((call) => {
        const [first = '', ...rest] = call.words;
        const references = Array.dedupe(rest.flatMap((word) => [word, ...word.split(/[\s",;<>]|(?<!:):(?!:)/v).filter(Boolean)]));
        return { ...call, first, references, root: owner(call.folder) };
    });
    const calls = Array.groupBy(declarations, Struct.get('root'));
    const included = stated.included.filter(active);
    const versioned = new Set(declarations.filter(({ name, words }) => name === 'project' && words.includes('VERSION')).map(Struct.get('root')));
    const keyed = ({ root, first }: (typeof declarations)[number]) => (first.includes('$') ? `${root} ${first}` : first);
    const naming = Array.groupBy(declarations, keyed);
    const targets = Record.map(
        Array.groupBy(
            declarations.filter(({ name }) => DECLARING.has(name)),
            keyed,
        ),
        (group, target) => ({ root: group[0].root, executable: group.some(({ name }) => name === 'add_executable'), words: Array.dedupe((naming[target] ?? []).flatMap(Struct.get('references'))) }),
    );
    const declared = Record.values(targets);
    const byRoot = Array.groupBy(declared, Struct.get('root'));
    const { reach } = Reach(
        declared,
        declared.flatMap((target) => target.words.flatMap((word) => Array.fromNullishOr(targets[word])).map((linked) => [target, linked] as const)),
    );
    const named = Record.fromIterableWith([...members, ...ports], ({ name, root }) => [name, root]);
    const definers = new Map([...stated.functions].map(([name, { file: from }]) => [name, owner(posix.dirname(from))] as const).filter(([, root]) => root !== tree));
    const required = ports.flatMap(({ root, dependencies }) => dependencies.flatMap((name) => Array.fromNullishOr(named[name])).map((target): RawProjectGraphDependency => ({ source: root, target, type: DependencyType.implicit })));
    const linking = members.flatMap(({ root, file: sourceFile }) => {
        const linked = (words: readonly string[]) => Array.dedupe(words.flatMap((name) => Array.fromNullishOr(targets[name]?.root ?? named[name] ?? definers.get(name.toLowerCase())))).filter((target) => target !== root && roots.has(target));
        const own = linked((calls[root] ?? []).flatMap(({ name, first, references }) => (FOLLOWING.has(name) ? [] : [name, first, ...references])));
        const elsewhere = linked((byRoot[root] ?? []).flatMap(Struct.get('words')));
        return [...own.map((target): RawProjectGraphDependency => ({ source: root, target, type: DependencyType.static, sourceFile })), ...Array.difference(elsewhere, own).map((target): RawProjectGraphDependency => ({ source: root, target, type: DependencyType.implicit }))];
    });
    const edges = [...required, ...linking];
    const dependenciesByRoot = Record.map(Array.groupBy(edges, Struct.get('source')), (group) => group.map(Struct.get('target')));
    const ancestors = new Set([...roots.keys()].flatMap(NxWorkspace.ancestors));
    const outside = Array.dedupe(
        declarations.flatMap(({ words, folder, root }) =>
            words
                .filter((word) => word.includes('/') && !word.includes('$'))
                .map((word) => CMakeLists.locate(word, folder))
                .filter((at) => NxWorkspace.isWorkspacePath(at) && !roots.has(at) && !ancestors.has(at) && owner(at) !== root)
                .map((at) => [root, at] as const),
        ),
    );
    const found = Array.groupBy(
        Array.zip(outside, Array.chunksOf(yield* glob(outside.flatMap(([, at]) => [escapeGlob(at), `${escapeGlob(at)}/**/*`])), 2)).flatMap(([[root, at], [stating, inside = []]]) =>
            stating.length + inside.length === 0 ? [] : [{ root, filesets: stating.length > 0 ? [NxWorkspace.fileset(at)] : [NxWorkspace.fileset(at, '**/*'), `!${NxWorkspace.fileset(at, '**/*.md')}`] }],
        ),
        Struct.get('root'),
    );

    // --- [INPUTS]

    const filesets = (files: readonly string[]) =>
        Array.dedupe(files.filter(NxWorkspace.isContained))
            .toSorted()
            .map((at) => NxWorkspace.fileset(at));
    const shared = stated.files.filter((at) => owner(at) === tree);
    const host = [...CMakeTree.identity.map((env) => ({ env })), { runtime: 'cmake --version' }, context.platformInput];
    const trackedPresets = new Set(presets.tracked);
    const presetInputs = Record.keys(presets.read)
        .filter(NxWorkspace.isContained)
        .map((at) => (trackedPresets.has(at) ? NxWorkspace.fileset(at) : { fileset: NxWorkspace.fileset(at), includeIgnored: true }));
    const treeInputs = [...presetInputs, ...filesets(shared), ...stated.modulePath.filter(NxWorkspace.isContained).map((folder) => NxWorkspace.fileset(folder, '*.cmake')), ...host];
    const toolchains = (selected: readonly (typeof plans)[number][]) => filesets(selected.flatMap(({ vcpkg }) => vcpkg.sources));
    const matches = Record.collect(options.hostLinks, (pattern, name) => ({ name, regex: new RegExp(pattern, 'u') }));
    const packaged = Record.collect({ ...DEFAULT_HOST_PACKAGES, ...options.hostPackages }, (namespace, name) => ({ name, test: (word: string) => word.startsWith(`${namespace}::`) }));
    const hosts = [...matches.map(({ name, regex }) => ({ name, test: (word: string) => regex.test(word) })), ...packaged];
    const hostOf = (words: readonly string[]) => hosts.find(({ test }) => words.some(test))?.name;
    const buildWeight = (rows: readonly { readonly jobs: number }[]) => rows.reduce((peak, { jobs }) => Math.max(peak, jobs), 1);
    const cmake = { executor: context.executor('cmake'), weight: cores };
    const rowOf = (verb: string, target: TargetConfiguration, extra?: Pick<Plugin['TargetRow'], 'merge' | 'sampling' | 'release'>) => ({ verb, ...extra, target: { ...cmake, ...target } });

    // --- [PROJECTS]

    const installs = new Set(members.filter(({ root }) => (versioned.has(root) ? [...(calls[root] ?? []), ...included] : (calls[root] ?? [])).some(({ name }) => name === 'install')).map(Struct.get('root')));
    const installable = Reach.from(
        [...installs].filter((root) => byRoot[root]?.some(Struct.get('executable')) === true),
        (root) => (dependenciesByRoot[root] ?? []).filter((dependency) => installs.has(dependency)),
    );
    const projects = Record.fromIterableWith(members, (member) => {
        const { root, binary } = member;
        const platforms = systems(member.conditions);
        const [building, checking, fixing] = platforms.some((system) => system === platform) ? [compiling, linting, applying] : [[], [], []];
        const name = root === tree ? title : member.name;
        const stating = calls[root] ?? [];
        const mine = byRoot[root] ?? [];
        const linked = mine.filter(Struct.get('executable')).map((target) => reach([target]).flatMap(Struct.get('words')));
        const includesPack = (commands: typeof stated.calls) => commands.some(({ name: command, words: [module] }) => command === 'include' && module === 'CPack');
        const reached = Reach.from([root], (at) => dependenciesByRoot[at] ?? []);
        const suite = stating.some(({ name: command }) => REGISTERING.test(command));
        const hosted = hostOf(linked.flat());
        const benched = linked.some((words) => words.some((word) => word === 'benchmark::benchmark' || word === 'benchmark::benchmark_main'));
        const covered = members.filter(({ root: at, within }) => within.includes(root) && (calls[at] ?? []).some(({ name: command }) => REGISTERING.test(command)));
        const suites = [root, ...covered.map(Struct.get('root'))].flatMap((at) => calls[at] ?? []);
        const directory = (folder: string) => posix.join(folder, binary);
        const releases = building.filter(({ configure }) => presets.value(configure, 'CMAKE_BUILD_TYPE') === 'Release');
        const configurations = Array.dedupe([...(benched ? releases : []), ...building]);
        const defaults = getNamedInputs(join(workspaceRoot, root), context)['default'] ?? ['{projectRoot}/**/*', '!{projectRoot}/**/*.md'];
        const external = reached.flatMap((at) => (found[at] ?? []).flatMap(Struct.get('filesets')));
        const shaders = platform === 'darwin' && reached.some((at) => (calls[at] ?? []).some(({ words }) => words.some((word) => word.endsWith('.metal')))) ? [{ runtime: 'xcrun --sdk macosx --show-sdk-build-version && xcrun --sdk macosx metal --version | head -n 1' }] : [];
        const memberInputs = [...treeInputs, ...external, ...shaders];
        const scopedInputs = (held: readonly (typeof plans)[number][]) => ['default', '^default', ...toolchains(held)];
        const outputAt = (folder: string, fallback: string, part: string) => (options.outputPath === undefined ? posix.join(directory(folder), fallback) : posix.join(context.resolveOutput(options.outputPath, root, name), part));
        const buildable = stating.some(({ name: command, words: [, kind = ''] }) => command === 'add_executable' || command === 'add_custom_target' || (command === 'add_library' && !['ALIAS', 'IMPORTED', 'INTERFACE'].includes(kind)));
        const packed = includesPack(stating) || (versioned.has(root) && includesPack(included)) ? building.flatMap((plan) => Array.fromNullishOr(plan.package).map((archive) => ({ ...plan, archive }))) : [];
        const stagedSubdirs = options.outputPath === undefined ? [...(packed.length > 0 ? ['packages/**'] : []), ...(benched && releases.length > 0 ? ['bench/**'] : [])] : [];
        const nested = members.filter((each) => NxWorkspace.ancestors(each.binary).includes(binary)).map((each) => `${escapeGlob(posix.relative(binary, each.binary))}/**`);
        const written = ({ configure, folder }: (typeof plans)[number]) =>
            Array.match(presets.outputs(configure).filter(NxWorkspace.isContained), {
                onEmpty: () => ({ kept: [posix.join(escapeGlob(directory(folder)), '**/*')], omitted: [...CONFIGURED, ...nested, ...stagedSubdirs].map((at) => posix.join(escapeGlob(directory(folder)), at)) }),
                onNonEmpty: (outputs) => ({ kept: outputs.map((at) => posix.join(escapeGlob(at), name)), omitted: [] }),
            });
        const tidy = (verb: string, selected: typeof plans, target: Pick<TargetConfiguration, 'cache' | 'metadata' | 'parallelism'>) =>
            when(mine.length === 0 ? [] : selected, (held) => {
                const launched = held.flatMap(Struct.get('tidy'));
                const configs = Array.dedupe(launched.map(({ config }) => Option.getOrUndefined(config)));
                const discovered = configs.includes(undefined);
                return rowOf(
                    verb,
                    {
                        ...target,
                        weight: buildWeight(held),
                        ...configured(held, ({ step }) => ({ tree, presets: [step] })),
                        inputs: [
                            'default',
                            ...toolchains(held),
                            ...reached
                                .filter((at) => at !== root && at !== tree)
                                .toSorted()
                                .flatMap((at) => [NxWorkspace.fileset(at, ...HEADERS), ...(ports.some((port) => port.root === at) ? [NxWorkspace.fileset(at, '**/*')] : [])]),
                            ...configs
                                .filter(Predicate.isNotUndefined)
                                .filter(NxWorkspace.isContained)
                                .map((at) => ({ fileset: NxWorkspace.fileset(at), includeIgnored: true })),
                            ...(discovered ? [...NxWorkspace.ancestors(root).map((at) => NxWorkspace.fileset(at, '.clang-tidy')), NxWorkspace.fileset(root, '**', '.clang-tidy')] : ['!{projectRoot}/**/.clang-tidy', '!{workspaceRoot}/**/.clang-tidy']),
                            ...Array.dedupe(launched.map(({ tool }) => tool.map(quoteShellArg).join(' '))).map((command) => ({ runtime: `${command} --version` })),
                        ],
                    },
                    { merge: root === tree },
                );
            });
        const rows = [
            ...when(buildable ? configurations : [], (held) => {
                const chosen = configured(held, (plan) => ({ tree, presets: [plan.step], outputs: written(plan).kept.map((at) => `{workspaceRoot}/${at}`) }));
                const omitted = held.flatMap((plan) => written(plan).omitted).map((at) => `!{workspaceRoot}/${at}`);
                const slots = Array.dedupe(Record.values(chosen.configurations).flatMap(({ outputs }) => outputs.keys().toArray())).map((index) => `{options.outputs.${index}}`);
                return rowOf('build', { weight: buildWeight(held), cache: true, ...chosen, ...(omitted.length > 0 && { outputs: [...slots, ...omitted] }), inputs: scopedInputs(held), metadata: describe(`Builds ${name} targets with CMake`, 'cmake --build', '--verbose') });
            }),
            ...tidy('check', checking, { cache: true, metadata: describe(`Checks ${name} with clang-tidy through CMake lint presets`, 'cmake --build', '--verbose') }),
            ...tidy('fix', fixing, { parallelism: false, metadata: describe(`Applies clang-tidy fixes exported by CMake fix presets to ${name}`, 'clang-apply-replacements --help', '--ignore-insert-conflict') }),
            ...when(suite ? building.flatMap((plan) => Array.fromNullishOr(plan.test).map((test) => ({ ...plan, test }))) : [], (held) =>
                rowOf(
                    hosted === undefined ? 'test' : 'test-host',
                    {
                        weight: held.reduce((peak, { test }) => Math.max(peak, presets.testJobs(test) ?? cores), 1),
                        cache: hosted === undefined && hostOf(suites.flatMap(({ first, references }) => [first, ...references])) === undefined,
                        ...configured(held, ({ test, folder, configure }) => ({ tree, presets: [{ configure }], commands: [['ctest', '--preset', test, '--test-dir', locate(tree, directory(folder))]] })),
                        dependsOn: [...(buildable ? [targetName('build')] : []), ...(covered.length > 0 ? [{ projects: covered.map(Struct.get('name')), target: targetName('build') }] : [])],
                        inputs: [...scopedInputs(held), ...Array.dedupe(held.flatMap(({ test, configure }) => presets.testEnvironment(test, configure))).map((variable) => ({ env: variable })), ...(covered.length > 0 ? [{ input: 'default', projects: covered.map(Struct.get('name')) }] : [])],
                        metadata: describe(`Runs ${hosted === undefined ? '' : `${hosted} host `}CTest suites of ${name}`, 'ctest --help', '--output-on-failure'),
                    },
                    suites.some((call) => call.name === 'catch_discover_tests') ? { sampling: { environment: 'TEST_RANDOM_SEED' } } : undefined,
                ),
            ),
            ...when(benched ? releases : [], (held) => {
                const { defaultConfiguration, ...base } = configured(held, ({ configure, folder }) => ({ tree, preset: configure, outputDir: outputAt(folder, 'bench', 'bench') }));
                const row = Plugin.bench(context, { weight: buildWeight(held), ...base, dependsOn: [targetName('build')], inputs: scopedInputs(held), description: `Runs Release Google Benchmark executables of ${name} and of its merge base in interleaved rounds and compares them`, help: 'cmake --build' });
                return { ...row, target: { ...row.target, defaultConfiguration } };
            }),
            ...when(installable.includes(root) ? configurations : [], (held) => {
                const prerequisites = members.filter(({ root: at }) => installs.has(at) && dependenciesByRoot[root]?.includes(at) === true).map(Struct.get('name'));
                return rowOf('install', {
                    executor: context.executor('install'),
                    weight: 1,
                    cache: false,
                    ...configured(held, (plan) => {
                        const { kept, omitted } = written(plan);
                        return { tree, preset: plan.step, built: buildable ? [...kept, ...omitted.map((at) => `!${at}`)] : [] };
                    }),
                    dependsOn: [...(buildable ? [targetName('build')] : []), ...(prerequisites.length > 0 ? [{ projects: prerequisites, target: targetName('install'), params: 'forward' as const }] : [])],
                    inputs: scopedInputs(held),
                    metadata: describe(`Installs ${name} under the install prefix of its configure preset or a --prefix argument`, 'cmake --install', '--prefix', 'stage'),
                });
            }),
            ...when(packed, (held) =>
                rowOf(
                    'pack',
                    {
                        weight: buildWeight(held),
                        cache: true,
                        ...configured(held, ({ archive, step, folder }) => {
                            const archives = outputAt(folder, 'packages', 'cpack');
                            return {
                                tree,
                                presets: [step],
                                commands: [
                                    ['cmake', '-E', 'rm', '-rf', locate(tree, archives)],
                                    ['cpack', '--preset', archive, '--config', locate(folder, posix.join(directory(folder), 'CPackConfig.cmake')), '-B', locate(folder, directory(folder)), '-D', `CPACK_OUTPUT_FILE_PREFIX=${locate(folder, archives)}`],
                                ],
                                outputs: [NxWorkspace.fileset(archives)],
                            };
                        }),
                        inputs: scopedInputs(held),
                        metadata: describe(`Packages ${name} with CPack`, 'cpack --help', '--verbose'),
                    },
                    versioned.has(root) ? { release: true } : undefined,
                ),
            ),
        ];
        return [root, { name, metadata: { platforms, ...(hosted !== undefined && { host: hosted }) }, ...(rows.some(({ release }) => release === true) && { release: {} }), namedInputs: { default: [...defaults, ...memberInputs] }, targets: rows }];
    });
    const { configures } = presets;
    const disposable = [...plans.map(Struct.get('folder')), ...layouts.flatMap(({ vcpkg }) => vcpkg.caches), ...configures.flatMap((name) => presets.value(name, 'TOOLCHAIN_LTO_CACHE_DIR') ?? []).map((at) => NxWorkspace.relativize(workspaceRoot, at))].filter(
        (at) => NxWorkspace.isContained(at) && !NxWorkspace.ancestorsOrSelf(tree).includes(at),
    );
    const manifests = Array.dedupeWith(
        layouts.flatMap(({ vcpkg }) => vcpkg.manifests.map((manifest) => ({ manifest, installed: vcpkg.installed }))),
        (one, other) => one.manifest === other.manifest,
    ).filter(({ manifest }) => NxWorkspace.isContained(manifest) && basename(manifest) === 'vcpkg.json');
    const workspaceRows = [
        ...when(configures, (held) =>
            rowOf('configure', {
                inputs: ['default', ...treeInputs, ...toolchains(plans)],
                options: { tree, presets: held.map((configure) => ({ configure })) },
                configurations: Record.fromIterableWith(presets.planned, ({ name, configure }) => [name, { presets: [{ configure }] }] as const),
                metadata: describe(`Configures every CMake preset tree of ${title}, as each task does for its own`, 'cmake --help'),
            }),
        ),
        ...when(manifests, (held) =>
            context.upgrade({
                options: {
                    cwd: tree,
                    commands: Array.map(held, ({ manifest, installed }) => {
                        const apply = Array.make('vcpkg', 'x-update-baseline', `--x-manifest-root=${locate(tree, posix.dirname(manifest))}`, `--x-install-root=${locate(tree, installed)}`, '--x-wait-for-lock');
                        return { apply, preview: [...apply, '--dry-run'] };
                    }),
                },
                inputs: held.map(({ manifest }) => NxWorkspace.fileset(posix.dirname(manifest), '{vcpkg,vcpkg-configuration}.json')),
                description: `Moves the baselines of ${held.map(Struct.get('manifest')).join(', ')} to the newest commit of each registry`,
                help: 'vcpkg help x-update-baseline',
            }),
        ),
    ];
    const built = projects[tree] ?? { name: title, targets: [] };
    return {
        projects: {
            ...Record.fromIterableWith(ports, ({ name, root, manifest }) => {
                const platforms = systems(layouts.flatMap(({ vcpkg }) => Array.fromNullishOr(vcpkg.platforms[name])));
                const installing = platforms.some((system) => system === platform) ? compiling.filter(({ vcpkg }) => vcpkg.selected.includes(name)) : [];
                const targeted = when(installing, (held) =>
                    rowOf('build', {
                        weight: buildWeight(held),
                        ...configured(held, ({ configure }) => ({ tree, presets: [{ configure }] })),
                        inputs: ['default', '^default', ...treeInputs, ...toolchains(held), ...filesets([manifest])],
                        metadata: describe(`Installs vcpkg port ${name} by configuring a CMake tree with cmake --preset`, 'cmake --help'),
                    }),
                );
                return [root, { name, metadata: { platforms }, targets: targeted }] as const;
            }),
            ...projects,
            [tree]: {
                ...(built.targets.length === 0 ? { name: title } : built),
                clean: {
                    cachePatterns: Array.dedupe(disposable)
                        .filter((at, _, all) => !NxWorkspace.ancestors(at).some((parent) => all.includes(parent)))
                        .map(escapeGlob),
                },
                targets: [...built.targets, ...workspaceRows],
            },
        },
        sources: Array.dedupe([...presets.tracked, ...stated.files, ...layouts.flatMap(({ vcpkg }) => vcpkg.sources), ...ports.map(Struct.get('manifest'))].filter(NxWorkspace.isContained)),
        listings: Array.dedupe([...layouts.flatMap(({ vcpkg }) => vcpkg.overlays).map((at) => `${escapeGlob(at)}/*/{vcpkg.json,CONTROL}`), ...outside.map(([, at]) => escapeGlob(at))]),
        installed: Array.difference(Array.dedupe([presets.user, ...Record.keys(presets.read)]), presets.tracked).map((at) => join(workspaceRoot, at)),
        environment: presets.environment,
        edges,
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/CMakePresets.json',
    options: Options,
    technology: 'cpp',
    versionActions: true,
    dependencies: true,
    nodes: (_missed, context) => (file) => {
        const lists = posix.join(posix.dirname(file), CMakeLists.filename);
        const stated = CMakeLists.read(context.workspaceRoot, lists);
        return stated.files.length > 0 ? analyzeTree(file, context, stated) : Effect.succeed({ sources: [file], installed: [join(context.workspaceRoot, lists)] });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
