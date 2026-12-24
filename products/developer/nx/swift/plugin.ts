import { basename, dirname, extname, join, posix, relative, resolve } from 'node:path';
import { platform } from 'node:process';
import { DependencyType, escapeGlob, getOutputsForTargetAndConfiguration, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Xcconfig } from '@rasm/nx/xcconfig';
import { Array, Cause, Effect, Glob, Option, Predicate, Record, RegExp, Result, Schema, Struct, UndefinedOr } from 'effect';
import type { SwiftPackage } from '#/swift-package';
import { XcodeProject } from '#/xcode-project';

// --- [VALUES] --------------------------------------------------------------------------

const CONTAINERS = '**/{Package.swift,*.xcodeproj/project.xcproj,*.xcodeproj/project.pbxproj,*.xcworkspace/contents.xcworkspacedata}';
const SDK = 'macosx';
const PLATFORMS = Option.toArray(NxWorkspace.platform(SDK));
const XCODE_VERSION = { runtime: 'xcodebuild -version' };
const APPLE_TOOLCHAIN = [{ runtime: `xcrun --sdk ${SDK} swift-frontend -print-target-info | plutil -extract compilerVersion raw - && xcrun --sdk ${SDK} --show-sdk-build-version && uname -sm` }, { env: 'TOOLCHAINS' }, { env: 'EXTERNAL_TOOLCHAINS_DIR' }] as const;
const SANITIZERS = { asan: ['-enableAddressSanitizer', 'YES', '-enableUndefinedBehaviorSanitizer', 'YES'], tsan: ['-enableThreadSanitizer', 'YES'] } as const;
const CXX_HEADERS = ['.H', '.hh', '.hpp', '.hxx', '.h++'];
const UNCACHED_TIDY_FLAGS = ['@', '-M', '-save-temps', '-fmodule', '-fcxx-modules', '-fimplicit-modules', '-fprebuilt-module-path', '--precompile'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

type LocalPackage = Omit<SwiftPackage, 'targets'> & { readonly listings: readonly string[]; readonly title: string; readonly root: string; readonly built: boolean; readonly targets: readonly PackageTarget[] };
type PackageTarget = SwiftPackage['targets'][number] & { readonly root: string };
type PackageNode = LocalPackage | PackageTarget;
type AnalyzedScheme = Effect.Success<ReturnType<typeof XcodeProject.analyze>>['containers'][number]['schemes'][number];
type Argv = Array.NonEmptyReadonlyArray<string>;

interface ProjectPart {
    readonly file: string;
    readonly root: string;
    readonly name: string;
    readonly technology: 'swift' | 'xcode';
    readonly targets: readonly Plugin['TargetRow'][];
    readonly release?: { readonly manifest: string; readonly feed?: string | undefined } | undefined;
    readonly buildFiles?: readonly string[];
    readonly clean?: Plugin['CleanContribution'] | undefined;
    readonly host?: PackageTarget['host'];
    readonly dependencies?: readonly string[];
}

const Options = Schema.Struct({ outputPath: Schema.optionalKey(Schema.NonEmptyString), exportOptions: Schema.optionalKey(Schema.NonEmptyString), swiftlint: Schema.optionalKey(Schema.NonEmptyString) });
const decodeBuildFiles = Schema.decodeUnknownOption(Schema.Struct({ buildFiles: Schema.NonEmptyArray(Schema.String) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPackagePath = (at: string) => extname(at) !== '.xcodeproj';
const rowName = ({ verb, merge, technology }: Plugin['TargetRow']) => [verb, ...(merge === true ? [technology] : [])].join('--');
const productTargets = ({ products, targets }: LocalPackage, names: readonly string[]) => targets.filter(({ name }) => products.some((product) => names.includes(product.name) && product.targets.includes(name)));
const joinDefined = (...words: readonly (string | undefined)[]) => words.filter(Predicate.isNotUndefined).join('-');

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: CONTAINERS,
    options: Options,
    versionActions: true,
    dependencies: ({ projects }) => {
        const consumers = Record.collect(projects, (source, { metadata }) => Option.match(decodeBuildFiles(metadata), { onNone: () => [], onSome: ({ buildFiles }) => buildFiles.map((at) => ({ source, at })) })).flat();
        const producers =
            consumers.length === 0
                ? []
                : Record.collect(projects, (name, data) =>
                      Array.dedupe(
                          Record.collect(data.targets ?? {}, (target, { outputs, configurations = {} }) =>
                              outputs === undefined ? [] : [undefined, ...Record.keys(configurations)].flatMap((configuration) => getOutputsForTargetAndConfiguration({ project: name, target, ...(configuration !== undefined && { configuration }) }, {}, { name, type: 'lib', data })),
                          ).flat(),
                      )
                          .filter((output) => !output.startsWith('!'))
                          .map((output) => ({ name, covering: Glob.make(`${output}{,/**}`, { dot: true }), ancestors: new Set(NxWorkspace.ancestorsOrSelf(output)) })),
                  ).flat();
        return consumers.flatMap(({ source, at }) => Array.dedupe(producers.filter(({ name, covering, ancestors }) => name !== source && (Glob.match(covering, at) || ancestors.has(at))).map(Struct.get('name'))).map((target): RawProjectGraphDependency => ({ source, target, type: DependencyType.implicit })));
    },
    nodes: Effect.fnUntraced(function* (_missed, context) {
        const { options, workspaceRoot, glob, relativize, executor, targetName, resolveOutput, publish, upgrade, cacheRoot, cores } = context;
        const configFiles = context.configFiles.toSorted();
        const manifests = configFiles.filter((file) => basename(file) === 'Package.swift');
        const [{ machine }, { NewerToolsError, SwiftPackage }, { bench }] = yield* Effect.all([Effect.promise(() => import('node:os')), Effect.promise(() => import('#/swift-package')), Effect.promise(() => import('#/executors/bench/executor'))], { concurrency: 'unbounded' });
        const reader = yield* SwiftPackage.open({ workspaceRoot, manifests, cacheRoot });
        const available = reader.installed.length > 0;
        const containerFiles = available ? configFiles.filter((file) => basename(file) === 'project.xcproj' || (basename(file) === 'contents.xcworkspacedata' && isPackagePath(dirname(dirname(file))))) : [];
        const xcodeCache = join(cacheRoot, 'xcode');
        const derivedData = join(xcodeCache, 'DerivedData');
        const analysis = yield* XcodeProject.analyze(workspaceRoot, containerFiles);
        const xcconfigs = yield* context.env('XCODE_XCCONFIG_FILE').pipe(
            Option.toArray,
            Effect.forEach((at) => Xcconfig.layers(workspaceRoot, resolve(workspaceRoot, at))),
        );
        const [xcconfigOverride, xcconfigInstalled] = Array.partition(xcconfigs.flat(), ({ path }) => Result.liftPredicate(relativize(path), NxWorkspace.isWorkspacePath, () => path));
        const containers = yield* Effect.forEach(
            analysis.containers,
            Effect.fnUntraced(function* (container) {
                const { path, file, schemes, buildFiles } = container;
                const workspace = extname(path) === '.xcworkspace';
                const packaging = Array.dedupe(schemes.filter(({ containers: held }) => workspace && held.some(isPackagePath)).map(Struct.get('name')));
                const owners = analysis.containers.filter((other) => extname(other.path) === '.xcworkspace' && other.projects.includes(path));
                const root = workspace ? path : dirname(path);
                const documents = buildFiles.filter((at) => NxWorkspace.isContained(at) && extname(at) === '.icon');
                return {
                    ...container,
                    root,
                    released: !workspace,
                    inputs: [file, ...container.inputs, ...xcconfigOverride],
                    schemes: schemes.filter(({ containers: held }) => held.length > 0),
                    packages: new Set(
                        schemes
                            .flatMap(Struct.get('containers'))
                            .filter(isPackagePath)
                            .map((at) => resolve(workspaceRoot, at)),
                    ),
                    codegen: yield* Effect.forEach(documents.slice(0, 1), () => context.codegen({ root, technology: 'xcode', module: `${context.pluginName}/icons`, options: { documents } })),
                    name: Predicate.isTupleOf(packaging, 1) ? packaging[0] : basename(path, extname(path)),
                    built: Predicate.isTupleOf(owners, 1) ? owners[0] : container,
                };
            }),
        );
        const sourceFolders = Array.dedupe(containers.flatMap(Struct.get('buildFiles'))).filter(NxWorkspace.isWorkspacePath);
        const sourceGlobs = sourceFolders.map((at) => posix.join(escapeGlob(at), `**/*{.swift,${[...SwiftPackage.clang.extensions].join(',')}}`));
        const sourceFiles = new Map(Array.zip(sourceFolders, sourceGlobs.length > 0 ? yield* glob(sourceGlobs) : []));
        const sourcesAt = (at: string) => [at, ...(sourceFiles.get(at) ?? [])];
        const [packages, unread] = yield* Effect.partition(available ? manifests : [], (file) => Effect.mapBoth(reader.read(file), { onFailure: (error) => ({ file, error }), onSuccess: ({ decoded, listings }) => ({ ...decoded, listings }) }), { concurrency: 'unbounded' });
        const [newer, unreadable] = Array.partition(unread, ({ file, error }) => (Schema.is(NewerToolsError)(error) ? Result.succeed(error.message) : Result.fail({ file, error })));
        const locals = packages.map((held): LocalPackage => {
            const builder = containers.findLast((container) => container.packages.has(resolve(workspaceRoot, held.folder)));
            const { name, root } = builder ?? { name: held.name, root: held.folder };
            return { ...held, title: held.name, name, root, built: builder !== undefined, targets: held.targets.map((target) => ({ ...target, root: target.separate ? target.at : root })) };
        });
        const modules = locals.flatMap(Struct.get('targets'));
        const [aliases, direct] = Array.partition(modules, (target) => (target.linked ? Result.succeed(target) : Result.fail(target)));
        const nativeOwners = new Map([...direct, ...aliases].toReversed().flatMap((target) => (target.headerRoot === undefined ? [] : [[target.at, target] as const])));
        const ownsCheck = (target: PackageTarget) => target.headerRoot === undefined || (!target.cmake && nativeOwners.get(target.at) === target);
        const rootOf = (node: PackageNode) => ('headerRoot' in node && node.headerRoot !== undefined ? (nativeOwners.get(node.at)?.root ?? node.root) : node.root);
        const byFolder = new Map(locals.map((local) => [resolve(workspaceRoot, local.folder), local] as const));
        const packageAt = (at: string) => Array.fromNullishOr(byFolder.get(resolve(workspaceRoot, at)));
        const links = locals.flatMap((local) => {
            const required = local.localDependencies.flatMap(({ key, path }) => Array.fromNullishOr(byFolder.get(path)).map((owner) => ({ key, owner })));
            const used = Array.cartesian(
                local.targets.flatMap((from) => from.productDependencies.map((use) => ({ from, ...use }))),
                required,
            ).filter(([{ owner }, { key }]) => owner === null || owner.toLowerCase() === key);
            const linkedOwners = new Set(used.map(([, { owner }]) => owner));
            return [
                ...required.filter(({ owner }) => !linkedOwners.has(owner)).map(({ owner }) => ({ from: local, to: owner })),
                ...local.targets.flatMap((from) => local.targets.filter(({ name }) => from.targetDependencies.includes(name)).map((to) => ({ from, to }))),
                ...used.flatMap(([{ from, used: product }, { owner }]) => productTargets(owner, [product]).map((to) => ({ from, to }))),
            ];
        });
        const { reach } = Reach<PackageNode>(
            [...locals, ...modules],
            links.map(({ from, to }) => [from, to] as const),
        );
        const inputsOf = (nodes: readonly PackageNode[]) => nodes.flatMap(Struct.get('inputs'));
        const projectContainers = new Map(containers.filter(Struct.get('released')).map((container) => [container.path, container] as const));
        const projectsFrom = (paths: readonly string[]) =>
            Reach.from(
                paths.flatMap((at) => Array.fromNullishOr(projectContainers.get(at))),
                ({ projects }) => projects.flatMap((at) => Array.fromNullishOr(projectContainers.get(at))),
            );
        const compilation = { weight: cores };
        const runTarget = (technology: ProjectPart['technology'] | 'swiftlint', verb: string, target: TargetConfiguration): Plugin['TargetRow'] => ({
            verb,
            technology,
            ...((verb === 'test' || verb === 'test-host') && { toolchain: SwiftPackage.home }),
            merge: verb === 'check' || verb === 'fix',
            target: { executor: executor('run'), ...(verb !== 'fix' && { cache: true }), ...target },
        });

        // --- [PACKAGES]

        const tidyTargets = (target: PackageTarget): readonly Plugin['TargetRow'][] => {
            const reached = reach([target]);
            const included = Array.dedupe(reached.flatMap((node) => ('headerRoot' in node ? Array.fromNullishOr(node.headerRoot) : []))).map((dir) => `-I${dir}`);
            const sources = Array.groupBy(
                target.sources.map((at) => posix.join(target.at, at)),
                extname,
            );
            const headers = Array.groupBy(target.headers, extname);
            const languages = { c: { filter: [], flags: [...included, ...target.compilerFlags.c] }, cxx: { filter: [`--header-filter=(^|/)${RegExp.escape(target.at)}/`], flags: [...included, ...target.compilerFlags.cxx] } } as const;
            const invocations = [
                ...SwiftPackage.clang.sources.map(({ extensions, language, flags }) => ({ files: extensions.flatMap((extension) => sources[extension] ?? []), language, flags })),
                { files: headers['.h'] ?? [], language: 'c' as const, flags: ['-x', 'c-header'] },
                { files: CXX_HEADERS.flatMap((extension) => headers[extension] ?? []), language: 'cxx' as const, flags: ['-x', 'c++-header'] },
            ].flatMap(({ files, language, flags }) => (files.length === 0 ? [] : [{ files, filter: languages[language].filter, flags: [...flags, ...languages[language].flags] }]));
            const lint = (cached: boolean, ...added: readonly string[]) =>
                invocations.map(({ files, filter, flags }): Argv => {
                    const argv = ['clang-tidy', '--experimental-custom-checks', '--allow-enabling-analyzer-alpha-checkers', '--checks=custom-*', '--quiet', ...filter, ...added, ...files, '--', ...flags] as const;
                    return cached && !flags.some((flag) => UNCACHED_TIDY_FLAGS.some((prefix) => flag.startsWith(prefix))) ? ['clang-tidy-cache', ...argv] : argv;
                });
            const configured = Array.dedupe([target.at, ...Array.fromNullishOr(target.headerRoot)].flatMap(NxWorkspace.ancestorsOrSelf)).map((at) => NxWorkspace.fileset(at, '.clang-tidy'));
            return invocations.length === 0
                ? []
                : [
                      runTarget('swift', 'check', { inputs: [...inputsOf(reached), ...configured, { runtime: 'clang-tidy --version' }, { runtime: `xcrun --sdk ${SDK} clang --version | head -n 1` }], options: { sdk: SDK, runs: [], checks: lint(true) } }),
                      runTarget('swift', 'fix', { options: { sdk: SDK, runs: lint(false, '--fix', '--warnings-as-errors=-*') } }),
                  ];
        };
        const packageParts = locals.flatMap((local): readonly ProjectPart[] => {
            const { file, folder, name, root, title, built, benchmarks, products, targets, requirements } = local;
            const technology = 'swift' as const;
            const scratch = SwiftPackage.scratch(cacheRoot, folder);
            const releaseProducts = SwiftPackage.products(scratch, 'Release');
            const closure = Reach.from([local], ({ localDependencies: held }) => held.flatMap(({ path }) => Array.fromNullishOr(byFolder.get(path))));
            const remote = closure.some(Struct.get('remote'));
            const localOwners = Array.dedupe(closure.map(Struct.get('name'))).filter((owner) => owner !== name);
            const resolvedLock = remote ? [NxWorkspace.fileset(folder, 'Package.resolved')] : [];
            const hashed = (members: readonly PackageTarget[], from: readonly PackageNode[] = [local]) => [...inputsOf(reach([...from, ...members])), ...resolvedLock];
            const buildInputs = hashed(targets.filter(({ type }) => type !== 'test'));
            const testInputs = hashed(targets);
            const releasing = products.some(({ shipped, dynamic }) => shipped || dynamic);
            const emitting = products.filter(({ targets: members }) => !members.every((member) => targets.some((target) => target.name === member && target.moduleType === 'SystemLibraryTarget')));
            const portable = Array.isReadonlyArrayNonEmpty(emitting) && emitting.every(({ binaries }) => binaries.length > 0) && NxWorkspace.isWorkspacePath(scratch);
            const outputsOf = (configuration: 'Debug' | 'Release') => {
                const bin = SwiftPackage.products(scratch, configuration);
                return portable ? [...products.flatMap(({ binaries }) => binaries.flatMap((at) => [at, `${at}.dSYM`])).map((at) => NxWorkspace.fileset(join(bin, at))), ...['*.bundle', '*.framework'].map((bundle) => NxWorkspace.fileset(bin, bundle))] : [];
            };
            const pin = (at: string, ...flags: readonly string[]) => ['--package-path', folder, '--scratch-path', at, ...flags, ...(remote ? ['--force-resolved-versions'] : []), SwiftPackage.caching, '--explicit-target-dependency-import-check', 'error', '--no-color-diagnostics', '--disable-index-store'] as const;
            const debugBuild = ['swift', 'build', ...pin(scratch)] as const;
            const releaseBuild = [...debugBuild, '--configuration', 'release'] as const;
            const builds = { debug: { runs: [debugBuild], outputs: outputsOf('Debug') }, release: { runs: [releaseBuild], outputs: outputsOf('Release') } };
            const checks = `Checks ${title} by building its SwiftPM targets`;
            const portableSuite = targets.find(({ type, host }) => type === 'test' && host === undefined);
            const hosted = built ? [] : targets.flatMap((target) => (target.type === 'test' && target.host !== undefined ? [{ ...target, host: target.host }] : []));
            const packageTargets: readonly Plugin['TargetRow'][] = [
                ...(built || benchmarks
                    ? []
                    : [
                          runTarget(technology, 'build', {
                              ...compilation,
                              cache: portable,
                              inputs: buildInputs,
                              options: builds.debug,
                              configurations: builds,
                              ...(releasing && { defaultConfiguration: 'release' }),
                              metadata: { description: `Builds ${title}${releasing ? ' in release by default' : ''}${portable ? ', caching its product files' : ''}`, help: Plugin.help('swift build --help', '--product', products[0]?.name ?? title) },
                          }),
                          ...(containers.some((container) => container.root === root)
                              ? []
                              : [
                                    portable
                                        ? { verb: 'check', technology, target: { executor: 'nx:noop', dependsOn: [targetName('build')], inputs: buildInputs, metadata: { description: checks } } }
                                        : runTarget(technology, 'check', { ...compilation, inputs: buildInputs, options: { runs: [releasing ? releaseBuild : debugBuild] }, metadata: { description: checks } }),
                                ]),
                          ...(portableSuite === undefined
                              ? []
                              : [
                                    runTarget(technology, 'test', {
                                        ...compilation,
                                        inputs: testInputs,
                                        options: { runs: [['swift', 'test', '--parallel', ...pin(scratch), ...hosted.flatMap((target) => ['--skip', `^${RegExp.escape(target.name)}\\.`])]] },
                                        metadata: { help: Plugin.help('swift test --help', '--filter', portableSuite.name) },
                                    }),
                                ]),
                      ]),
                upgrade({
                    technology,
                    inputs: testInputs,
                    ...(localOwners.length > 0 && { dependsOn: [{ projects: localOwners, target: targetName('upgrade'), params: 'forward' as const }] }),
                    options: { commands: [{ executor: executor('upgrade'), options: { packages: [folder], requirements } }] },
                    description: `Moves the remote requirements of ${title} to the newest releases their ranges allow and updates Package.resolved`,
                    help: 'swift package update --help',
                }),
            ];
            const scratches = Array.dedupe([scratch, ...(benchmarks ? Record.values(bench.modes).map(({ traits }) => SwiftPackage.traited(scratch, traits).scratch) : [])]);
            const clean: Plugin['CleanContribution'] = {
                patterns: scratches.map((at) => `${Glob.escape(at)}/!(artifacts|checkouts|repositories|workspace-state.json)`),
                cachePatterns: scratches.map(Glob.escape),
                metadata: { description: `Removes the build artifacts of each build folder of ${title}, trait builds included, and under configuration cache each whole build folder, dependency checkouts included` },
            };
            const suites = (built ? [] : targets).flatMap((target): readonly ProjectPart[] => {
                const { suite } = target;
                const inputs = Array.dedupe(hashed([target], []));
                const traited = SwiftPackage.traited(scratch, bench.modes.timed.traits);
                const output = options.outputPath === undefined ? {} : { outputDir: resolveOutput(options.outputPath, target.at, target.name) };
                const row = { technology, toolchain: SwiftPackage.home, ...compilation, inputs };
                return suite === undefined
                    ? []
                    : [
                          {
                              file,
                              name: target.name,
                              root: target.at,
                              technology,
                              host: links.some(({ from, to }) => from === target && 'shaders' in to && to.shaders) ? 'metal' : target.host,
                              targets: [
                                  runTarget(technology, 'build', {
                                      ...compilation,
                                      cache: false,
                                      inputs,
                                      options: { runs: [['swift', 'build', ...pin(traited.scratch, ...traited.flags), '--configuration', 'release', '--product', target.name]] },
                                      metadata: { description: `Builds benchmark target ${target.name} of ${title} in release`, help: Plugin.help('swift build --help', '--jobs', '4') },
                                  }),
                                  suite.gated
                                      ? Plugin.bench(context, {
                                            ...row,
                                            options: { packagePath: folder, target: target.name, ...output },
                                            configurations: { stacks: { mode: 'stacks' } },
                                            description: `Runs Release benchmark target ${target.name} of ${title} via ordo-one/benchmark, comparing it with the merge base`,
                                            help: 'swift package benchmark --help',
                                        })
                                      : Plugin.bench(context, { ...row, options: { packagePath: folder, mode: 'executable', executable: target.name, ...output }, description: `Runs companion executable ${target.name} of ${title} in release`, help: 'swift run --help' }),
                              ],
                          },
                      ];
            });
            const hosts = Array.dedupe(suites.map(Struct.get('host')));
            const deliver = (target: PackageTarget, project: { readonly root: string; readonly name: string }): Pick<ProjectPart, 'targets' | 'release'> => {
                const { product, plist } = target;
                const signed = { run: [...releaseBuild, '--product', product ?? ''], sign: ['codesign', '--force', '--options', 'runtime', ...target.entitlements.flatMap((at) => ['--entitlements', at])], executable: join(releaseProducts, product ?? '') };
                const inputs = hashed(productTargets(local, Array.fromNullishOr(product)).filter(({ type }) => type !== 'test'));
                const productDir = options.outputPath === undefined ? releaseProducts : join(resolveOutput(options.outputPath, project.root, project.name), 'products', product ?? '');
                const outputs = [NxWorkspace.fileset(join(productDir, `${product}.zip`))];
                const installs: readonly Plugin['TargetRow'][] = products.some(({ name: held, shipped }) => shipped && held === product)
                    ? []
                    : [{ verb: 'install', technology, target: { executor: executor('install'), ...compilation, inputs, options: { products: [{ ...signed, product }] }, metadata: { help: Plugin.help('swift build --help', '--jobs', '4') } } }];
                const packs = Array.fromNullishOr(plist).map((at): Plugin['TargetRow'] => ({
                    verb: 'pack',
                    release: true,
                    technology,
                    target: {
                        executor: executor('pack'),
                        ...compilation,
                        cache: true,
                        inputs: [NxWorkspace.fileset(at), ...inputs, { env: 'ASC_API_KEY_ID' }],
                        options: { products: [{ ...signed, folder: productDir }], outputs },
                        configurations: { release: { release: true, outputs } },
                        metadata: { help: Plugin.help('man ditto', '--norsrc') },
                    },
                }));
                return product === undefined ? { targets: [] } : { targets: [...installs, ...packs], ...(plist !== undefined && { release: { manifest: relative(project.root, plist) } }) };
            };
            const partOf = (target: PackageTarget | undefined, part: Pick<ProjectPart, 'root' | 'name' | 'clean' | 'host'>, rows: readonly Plugin['TargetRow'][] = []): ProjectPart => {
                const delivered = target === undefined ? { targets: [] } : deliver(target, part);
                return { file, technology, ...part, ...delivered, targets: [...rows, ...(target !== undefined && ownsCheck(target) ? tidyTargets(target) : []), ...delivered.targets] };
            };
            return [
                partOf(
                    targets.find((target) => target.name === title),
                    { name, root, clean, host: Predicate.isTupleOf(hosts, 1) ? hosts[0] : undefined },
                    packageTargets,
                ),
                ...(benchmarks ? [] : targets.filter((target) => target.type !== 'test' && target.name !== title && ownsCheck(target)).map((target) => partOf(target, { name: target.name, root: target.at }))),
                ...hosted.map((target): ProjectPart => ({
                    file,
                    name: target.name,
                    root: target.at,
                    technology,
                    host: target.host,
                    dependencies: [root],
                    targets: [
                        runTarget(technology, 'test-host', {
                            cache: false,
                            parallelism: false,
                            ...compilation,
                            inputs: testInputs,
                            options: { runs: [['swift', 'test', ...pin(scratch), '--filter', `^${RegExp.escape(target.name)}\\.`]] },
                            metadata: { description: `Runs ${target.host} host tests of ${target.name} through ${title}`, help: Plugin.help('swift test --help', '--verbose') },
                        }),
                    ],
                })),
                ...suites,
            ];
        });
        // --- [CONTAINERS]

        const containerParts = containers
            .filter((container) => container.packages.isSubsetOf(new Set(byFolder.keys())))
            .flatMap((container): readonly ProjectPart[] => {
                const { path, file, schemes, root, name, built, codegen, released } = container;
                const technology = 'xcode' as const;
                const output = options.outputPath === undefined ? undefined : resolveOutput(options.outputPath, root, name);
                const lead = built.path === path ? schemes[0] : undefined;
                const nested = extname(built.path) === '.xcworkspace';
                const lock = join(built.path, nested ? '' : 'project.xcworkspace', 'xcshareddata', 'swiftpm', 'Package.resolved');
                const flags = [nested ? '-workspace' : '-project', built.path, '-skipMacroValidation', '-skipPackagePluginValidation'] as const;
                const stateIn = (folder: string) => ['-derivedDataPath', folder, '-clonedSourcePackagesDirPath', join(xcodeCache, 'SourcePackages')] as const;
                const invokeIn = (folder: string, action: string, scheme: string, ...added: readonly string[]): Argv => ['xcodebuild', action, ...flags, ...stateIn(folder), '-onlyUsePackageVersionsFromResolvedFile', '-IDEBuildingContinueBuildingAfterErrors=YES', '-scheme', scheme, ...added];
                const invoke = (action: string, scheme: string, ...added: readonly string[]) => invokeIn(derivedData, action, scheme, ...added);
                const destination = ['-destination', `platform=macOS,arch=${machine()},variant=macos`] as const;
                const generic = ['-destination', 'generic/platform=macOS'] as const;

                // --- [SCOPES]

                const scopeOf = (entries: AnalyzedScheme['testables'], files: readonly string[]) => {
                    const projects = projectsFrom([...entries.map(Struct.get('container')), ...(released ? [path] : [])]);
                    const direct = entries.flatMap(({ container: at, target }) => packageAt(at).flatMap((local) => [local, ...local.targets.filter((member) => member.name === target), ...productTargets(local, [target])]));
                    const linked = projects.flatMap(({ products }) => Record.collect(products, (at, names) => packageAt(at).flatMap((local) => [local, ...productTargets(local, names)])).flat());
                    return { projects, files, members: reach([...direct, ...linked]) };
                };
                const scopeFor = (action: keyof AnalyzedScheme['actions'], selected = schemes) =>
                    scopeOf(
                        selected.flatMap(({ actions }) => actions[action]),
                        selected.map(Struct.get('file')),
                    );
                const [buildScope, checkScope, archiveScope] = [
                    scopeFor('build'),
                    scopeFor('analyze'),
                    scopeFor(
                        'archive',
                        schemes.filter(({ archive }) => archive !== undefined),
                    ),
                ];
                const suiteSchemes = schemes.filter(Struct.get('tests'));
                const scopes = [buildScope, checkScope, scopeFor('test', suiteSchemes), archiveScope];
                const packaged = Array.dedupe(scopes.flatMap(Struct.get('members'))).filter((node): node is LocalPackage => 'title' in node);
                const seed = packaged[0] === undefined ? undefined : join(packaged[0].folder, 'Package.resolved');
                const shared = [file, built.file, lock, ...container.inputs.filter((at) => extname(at) !== '.xctestplan'), ...Array.fromNullishOr(seed)];
                const filesets = (files: readonly string[], tested: boolean) => files.filter((at) => NxWorkspace.isContained(at) && (tested || extname(at) !== '.xctestplan')).map((at) => NxWorkspace.fileset(at));
                const inputsFor = ({ projects, files, members }: ReturnType<typeof scopeOf>, tested = false): NonNullable<TargetConfiguration['inputs']> => [
                    ...projects.flatMap(({ root: at }) => [NxWorkspace.fileset(at, '**/*'), `!${NxWorkspace.fileset(at, '**/*.md')}`, ...(tested ? [] : [`!${NxWorkspace.fileset(at, '**/*.xctestplan')}`])]),
                    ...filesets(
                        [...shared, ...projects.flatMap(Struct.get('inputs'))].filter((at) => extname(at) !== '.xctestplan'),
                        tested,
                    ),
                    ...filesets(files, tested),
                    ...inputsOf(members),
                    ...projects
                        .flatMap(({ buildFiles, scriptFiles }) => [...buildFiles, ...scriptFiles])
                        .filter(NxWorkspace.isContained)
                        .flatMap((at) => [escapeGlob(at), posix.join(escapeGlob(at), '**/*')])
                        .flatMap((at) => [posix.join('{workspaceRoot}', at), { dependentTasksOutputFiles: at }]),
                    XCODE_VERSION,
                ];
                const buildInputs = inputsFor(buildScope);

                // --- [TARGETS]

                const generating = codegen.map(() => targetName('codegen'));
                const compiling = [...(released ? [`^${targetName('build')}`, `^${targetName('codegen')}`] : []), ...generating];
                const dependsOn = compiling.length > 0 ? { dependsOn: compiling } : {};
                const syncing = schemes.some(({ containers: held }) => held.every(isPackagePath)) ? { syncGenerators: [executor('package-schemes')] } : {};
                const run = { ...compilation, cache: xcconfigInstalled.length === 0, ...syncing };
                const configured = Record.fromIterableWith(container.configurations, (configuration) => [configuration, ['-configuration', configuration]] as const);
                const launches = Array.dedupe(schemes.flatMap(({ launch }) => Array.fromNullishOr(launch)));
                const launched = Predicate.isTupleOf(launches, 1) ? { defaultConfiguration: launches[0].toLowerCase() } : {};
                const configurationOf = (action: keyof AnalyzedScheme['configurations']) => schemes[0]?.configurations[action] ?? 'Debug';
                const logOf = (configuration: string) => join(derivedData, 'Logs', `${configuration}.log`);
                const logged = (configuration: string) => (options.swiftlint === undefined ? {} : { log: logOf(configuration) });
                const builds = schemes.map(({ name: scheme }) => invoke('build', scheme, ...destination));
                const analyses = (added: readonly string[]) => schemes.map(({ name: scheme }) => invoke('analyze', scheme, ...destination, ...added));
                const lint = (configuration: string, sources: readonly string[], record: { readonly folders: readonly string[]; readonly runs?: readonly Argv[] }) => ({
                    checks: Array.fromNullishOr(options.swiftlint).flatMap((config) => (sources.length === 0 ? [] : [['swiftlint', 'analyze', '--quiet', '--config', config, '--compiler-log-path', logOf(configuration), ...sources]])),
                    log: logOf(configuration),
                    ...(sources.length > 0 && { record }),
                });
                const lintInputs = Array.fromNullishOr(options.swiftlint).flatMap((config) => [NxWorkspace.fileset(config), { runtime: 'swiftlint version' }]);
                const compiled = checkScope.projects.flatMap(Struct.get('buildFiles')).flatMap(sourcesAt).filter(NxWorkspace.isContained);
                const appSources = released && options.swiftlint !== undefined ? Array.dedupe(compiled.filter((at) => extname(at) === '.swift')).toSorted() : [];
                const linted =
                    released || options.swiftlint === undefined
                        ? []
                        : checkScope.members.flatMap((member) => {
                              const sources = 'moduleType' in member && member.moduleType === 'SwiftTarget' ? member.sources.filter((at) => extname(at) === '.swift').map((at) => posix.join(member.at, at)) : [];
                              return 'moduleType' in member && sources.length > 0 ? [{ member, sources }] : [];
                          });
                const analyzing = compiled.some((at) => SwiftPackage.clang.extensions.has(extname(at))) || (!released && checkScope.members.some((member) => 'moduleType' in member && member.moduleType === 'ClangTarget')) || appSources.length > 0 || linted.length > 0;
                const analyzed = (configuration: string, added: readonly string[] = []) => ({ runs: analyses(added), ...lint(configuration, appSources, { folders: [] }) });

                // --- [TESTS]

                const tests = suiteSchemes.flatMap(({ name: scheme, plans, testables }) =>
                    (plans.length === 0 ? [{ name: undefined, file: undefined, default: true, codeCoverage: false, entries: testables }] : plans).map(({ name: plan, file: planFile, default: primary, codeCoverage = false, entries }) => {
                        const hosted = entries.flatMap(({ container: at, target }) => packageAt(at).flatMap(({ targets }) => targets.filter((member) => member.name === target && member.type === 'test' && member.host !== undefined)));
                        return { scheme, plan, planFile, primary, codeCoverage, entries, hosted, bundle: joinDefined(scheme, plan), product: joinDefined(scheme, plan), selection: Array.empty<string>() };
                    }),
                );
                type Row = (typeof tests)[number];
                const portable = (rows: readonly Row[]) =>
                    rows.flatMap((row) => (row.hosted.length > 0 && row.hosted.length === row.entries.length ? [] : [{ ...row, product: joinDefined(row.product, row.hosted.length > 0 ? 'portable' : undefined), selection: row.hosted.map((member) => `-skip-testing:${member.name}`) }]));
                const byPlan = (rows: readonly Row[]) => Array.groupBy(rows, ({ plan = '' }) => plan.toLowerCase());
                const [primary, secondary] = Array.partition(tests, (row) => (row.primary ? Result.succeed(row) : Result.fail(row)));
                const plans = Record.filter(Record.map(byPlan(secondary), portable), (rows) => rows.length > 0);
                const defaults = Array.match(portable(primary), { onNonEmpty: (rows): readonly Row[] => rows, onEmpty: () => Record.values(plans).flat() });
                const productsOf = (product: string, variant?: string) => join(xcodeCache, 'Products', `${joinDefined(product, variant)}.xctestproducts`);
                const planned = (plan: string | undefined) => (plan === undefined ? [] : ['-testPlan', plan]);
                const runTests = (rows: readonly Row[], variant?: string) => ({
                    runs: [],
                    checks: rows.map(({ product, plan, selection }): Argv => ['xcodebuild', 'test-without-building', ...destination, '-testProductsPath', productsOf(product, variant), ...planned(plan), ...selection]),
                    ...(output !== undefined && { results: rows.map(({ bundle }) => join(output, 'results', `${joinDefined(bundle, variant)}.xcresult`)), stage: join(xcodeCache, 'Results') }),
                });
                const buildTests = (rows: readonly Row[], added: readonly string[] = [], variant?: string) => {
                    const selected = Array.dedupeWith(rows, (left, right) => left.product === right.product);
                    const sanitizer = variant !== undefined && variant in SANITIZERS ? variant : undefined;
                    return {
                        runs: selected.map(({ scheme, plan, product, codeCoverage }) => invokeIn(joinDefined(derivedData, sanitizer, codeCoverage ? 'coverage' : undefined), 'build-for-testing', scheme, ...destination, '-testProductsPath', productsOf(product, variant), ...planned(plan), ...added)),
                        ...(sanitizer === undefined && selected.every(({ codeCoverage }) => !codeCoverage) && logged(variant ?? configurationOf('test'))),
                    };
                };
                const tested = (rows: readonly Row[], added?: readonly string[], variant?: string) => ({ ...runTests(rows, variant), ...buildTests(rows, added, variant) });
                const resultsOf = (sizes: readonly number[]) => (output === undefined ? {} : { outputs: Array.makeBy(Math.max(...sizes), (index) => `{options.results.${index}}`) });
                const testInputs = (rows: readonly Row[]) => {
                    const selected = schemes.filter((scheme) => rows.some((row) => row.scheme === scheme.name));
                    return inputsFor(scopeOf([...selected.flatMap(Struct.get('testBuilds')), ...rows.flatMap(Struct.get('entries'))], [...selected.map(Struct.get('file')), ...rows.flatMap(({ planFile }) => Array.fromNullishOr(planFile))]), true);
                };
                const hostedTests = tests.filter(({ hosted }) => hosted.length > 0);
                const testCounts = [defaults.length, ...Record.values(plans).map(Array.length)];

                // --- [DELIVERY]

                const installation = output === undefined ? join(xcodeCache, 'Installation', name) : join(output, 'installation');
                const installable = schemes.flatMap(({ name: scheme, archive, launch }) =>
                    Array.fromNullishOr(archive).map(({ configuration, feed }) => {
                        const install = (selected: string, target: readonly string[]) => ({ run: invoke('install', scheme, ...target, '-configuration', selected), folder: join(installation, scheme, selected) });
                        const archivePath = join(output ?? '', 'archives', scheme, `${scheme}.xcarchive`);
                        return {
                            feed,
                            install: install(configuration, generic),
                            launched: Array.fromNullishOr(launch).map((selected) => ({ configuration: selected.toLowerCase(), install: install(selected, destination) })),
                            archive: { run: invoke('archive', scheme, ...generic, '-archivePath', archivePath, '-configuration', configuration), path: archivePath, folder: join(output ?? '', 'packages', scheme) },
                        };
                    }),
                );
                const archives = output === undefined ? [] : installable.map(Struct.get('archive'));
                const feeds = Array.dedupe(archives.length > 0 && released ? installable.flatMap(({ feed }) => Array.fromNullishOr(feed)) : []);
                const archiveInputs = installable.length > 0 ? inputsFor(archiveScope) : [];
                const upgrading = Array.dedupe(packaged.map(Struct.get('name'))).filter((held) => held !== name);
                const targets: readonly Plugin['TargetRow'][] = [
                    ...codegen.map(Struct.get('row')),
                    ...(schemes.length === 0
                        ? []
                        : [
                              runTarget(technology, 'build', {
                                  ...run,
                                  cache: false,
                                  inputs: buildInputs,
                                  ...dependsOn,
                                  options: { runs: builds, ...logged(configurationOf('build')) },
                                  configurations: Record.mapEntries(configured, (added, variant) => [variant.toLowerCase(), { runs: builds.map((argv) => [...argv, ...added]), ...logged(variant) }]),
                                  ...launched,
                                  metadata: { description: 'Builds each shared scheme for the architecture of this Mac only', help: Plugin.help('xcodebuild build -help', '-quiet') },
                              }),
                          ]),
                    ...(analyzing
                        ? [
                              runTarget(technology, 'check', {
                                  ...run,
                                  inputs: [...inputsFor(checkScope), ...(appSources.length > 0 ? lintInputs : [])],
                                  ...dependsOn,
                                  options: analyzed(configurationOf('analyze')),
                                  configurations: Record.mapEntries(configured, (added, variant) => [variant.toLowerCase(), analyzed(variant, added)]),
                                  ...launched,
                                  metadata: { description: `Analyzes each shared scheme for the architecture of this Mac only${appSources.length > 0 ? ', then runs the SwiftLint analyzer rules over the compiler invocation of its sources' : ''}`, help: Plugin.help('xcodebuild analyze -help', '-quiet') },
                              }),
                          ]
                        : []),
                    ...(linted.length > 0 ? [{ verb: 'check', target: { dependsOn: ['...', { projects: linted.map(({ member }) => member.name), target: targetName('check', 'swiftlint') }] } }] : []),
                    ...Array.fromNullishOr(lead).map(({ name: scheme }) =>
                        upgrade({
                            technology,
                            parallelism: false,
                            inputs: buildInputs,
                            ...(upgrading.length > 0 && { dependsOn: [{ projects: upgrading, target: targetName('upgrade'), params: 'forward' as const }] }),
                            options: { commands: [{ executor: executor('upgrade'), options: { containers: [{ lock, ...(seed !== undefined && { seed }), resolve: ['xcodebuild', '-resolvePackageDependencies', ...flags, ...stateIn(derivedData), '-scheme', scheme] }] } }] },
                            description: seed === undefined ? `Moves Package.resolved of ${name} to the newest releases its requirements allow` : `Links Package.resolved of ${name} to ${seed}, then resolves its packages`,
                            help: 'xcodebuild -resolvePackageDependencies -help',
                        }),
                    ),
                    ...(hostedTests.length > 0
                        ? [
                              runTarget(technology, 'build-for-testing', {
                                  ...run,
                                  cache: false,
                                  inputs: testInputs(hostedTests),
                                  ...dependsOn,
                                  options: buildTests(hostedTests),
                                  metadata: { description: 'Builds the tests of each plan holding a hosted suite once for those suites to run', help: Plugin.help('xcodebuild build-for-testing -help', '-quiet') },
                              }),
                          ]
                        : []),
                    ...(defaults.length > 0
                        ? [
                              runTarget(technology, 'test', {
                                  ...run,
                                  inputs: testInputs([...defaults, ...Record.values(plans).flat()]),
                                  ...dependsOn,
                                  options: tested(defaults),
                                  ...resultsOf(testCounts),
                                  configurations: { ...Record.mapEntries({ ...configured, ...SANITIZERS }, (added, variant) => [variant.toLowerCase(), tested(defaults, added, variant)]), ...Record.map(plans, (rows) => tested(rows)) },
                                  metadata: { description: 'Tests the default test plan of each shared scheme, or a non-default plan under the configuration of its lowercase name', help: Plugin.help('xcodebuild test-without-building -help', '-quiet') },
                              }),
                          ]
                        : []),
                    ...(installable.length > 0
                        ? [
                              {
                                  verb: 'install',
                                  technology,
                                  target: {
                                      executor: executor('install'),
                                      ...compilation,
                                      dependsOn: compiling,
                                      inputs: archiveInputs,
                                      options: { runs: installable.map(Struct.get('install')), ...(output !== undefined && { symbols: join(output, 'dSYMs') }) },
                                      configurations: Record.map(Array.groupBy(installable.flatMap(Struct.get('launched')), Struct.get('configuration')), (rows) => ({ runs: rows.map(Struct.get('install')) })),
                                      metadata: { help: Plugin.help('xcodebuild install -help', '-jobs', '4') },
                                  },
                              },
                          ]
                        : []),
                    ...(archives.length > 0
                        ? [
                              runTarget(technology, 'archive', {
                                  ...run,
                                  inputs: archiveInputs,
                                  dependsOn: compiling,
                                  options: { runs: archives.map(Struct.get('run')), outputs: archives.map((archive) => NxWorkspace.fileset(archive.path)) },
                                  metadata: { description: 'Archives each scheme its archive action builds for release under the artifacts folder of this project', help: Plugin.help('xcodebuild archive -help', '-archivePath') },
                              }),
                              {
                                  verb: 'pack',
                                  release: true,
                                  technology,
                                  target: {
                                      executor: executor('pack'),
                                      ...compilation,
                                      cache: run.cache,
                                      dependsOn: [targetName('archive')],
                                      inputs: [{ dependentTasksOutputFiles: '**/*' }, ...Array.fromNullishOr(options.exportOptions).map((at) => NxWorkspace.fileset(at)), { env: 'ASC_API_KEY_ID' }, XCODE_VERSION],
                                      options: { exports: archives.map((archive) => ({ archive: archive.path, outputDir: archive.folder })), outputs: archives.map(({ folder }) => NxWorkspace.fileset(folder, '*.zip')), ...Struct.pick(options, ['exportOptions']) },
                                      configurations: { release: { release: true, outputs: archives.map(({ folder }) => NxWorkspace.fileset(folder, '*.dmg')) } },
                                      metadata: { help: Plugin.help('man ditto', '--norsrc') },
                                  },
                              },
                          ]
                        : []),
                    ...(Array.isReadonlyArrayNonEmpty(feeds)
                        ? [
                              publish({
                                  technology,
                                  dependsOn: [targetName('pack')],
                                  files: ['**/[!.]*.dmg'],
                                  options: {
                                      credentials: ['SPARKLE_ED_PRIVATE_KEY', 'SPARKLE_REMOTE'],
                                      commands: Array.flatMap(feeds, (feed) => {
                                          const { href, pathname } = new URL(feed);
                                          const prefix = posix.dirname(pathname).slice(1);
                                          const appcast = posix.basename(pathname) === 'appcast.xml' ? [] : ['-o', `{args.scratch}/${posix.basename(pathname)}`];
                                          return Array.make(
                                              ['sh', '-c', 'rclone sync "${SPARKLE_REMOTE%/}/$1" "$2"', '_', prefix, '{args.scratch}'] as const,
                                              ['sh', '-c', 'dest=$(basename "$1" .dmg) && cp "$1" "$2/${dest}-$3.dmg"', '_', '{args.file}', '{args.scratch}', '{args.version}'] as const,
                                              ['sh', '-c', 'printenv SPARKLE_ED_PRIVATE_KEY | generate_appcast "$@"', '_', '--ed-key-file', '-', '--download-url-prefix', new URL('.', href).href, '--auto-prune-update-files', ...appcast, '{args.scratch}'] as const,
                                              ['sh', '-c', 'rclone sync "$1" "${SPARKLE_REMOTE%/}/$2"', '_', '{args.scratch}', prefix] as const,
                                          );
                                      }),
                                  },
                                  help: 'generate_appcast --help',
                              }),
                          ]
                        : []),
                ];
                const installed = installable.length > 0 ? [Glob.escape(installation)] : [];
                const clean: Plugin['CleanContribution'] | undefined =
                    lead === undefined
                        ? installed.length === 0
                            ? undefined
                            : { patterns: installed, metadata: { description: `Removes the declared outputs and installation folder of ${name}` } }
                        : {
                              parallelism: false,
                              commands: [invoke('clean', lead.name)],
                              patterns: [Glob.escape(join(xcodeCache, 'Products')), ...installed],
                              cachePatterns: [Glob.escape(xcodeCache)],
                              metadata: { description: `Removes the build folders of every scheme of ${built.path} and its installation folder, and under configuration cache the DerivedData, package checkouts, and test products of this checkout`, help: Plugin.help('xcodebuild clean -help', '-quiet') },
                          };
                return [
                    {
                        file,
                        root,
                        name,
                        technology,
                        targets,
                        clean,
                        release: released && archives.length > 0 ? { manifest: relative(root, file), feed: feeds[0] } : undefined,
                        buildFiles: Array.dedupe(scopes.flatMap(({ projects }) => projects.flatMap(({ buildFiles, scriptFiles }) => [...buildFiles, ...scriptFiles]))).filter(NxWorkspace.isContained),
                    },
                    ...linted.map(({ member, sources }): ProjectPart => {
                        const members = reach([member]);
                        const folders = members.flatMap((node) => ('moduleType' in node && node.moduleType === 'SwiftTarget' ? [node.at] : []));
                        return {
                            file,
                            root: member.at,
                            name: member.name,
                            technology,
                            targets: [
                                runTarget('swiftlint', 'check', {
                                    ...run,
                                    weight: 1,
                                    inputs: [...inputsFor({ ...checkScope, members }), ...lintInputs],
                                    dependsOn: [{ projects: [name], target: targetName('check', technology) }],
                                    options: { runs: [], ...lint(configurationOf('analyze'), sources, { folders, runs: analyses([]) }) },
                                    metadata: { description: `Runs the SwiftLint analyzer rules over the compiler invocation of ${member.name}`, help: Plugin.help('swiftlint analyze --help', '--quiet') },
                                }),
                            ],
                        };
                    }),
                    ...Array.dedupe(tests.flatMap(Struct.get('hosted'))).map((member): ProjectPart => {
                        const eligible = tests.filter(({ hosted }) => hosted.includes(member));
                        const defaulted = eligible.filter(Struct.get('primary'));
                        const hosting = defaulted.length > 0 ? defaulted : eligible;
                        const variants = byPlan(Array.difference(eligible, hosting));
                        const reached = reach([member]);
                        const selected = (rows: readonly Row[]) => runTests(rows.map((row) => ({ ...row, bundle: joinDefined(row.bundle, member.name), selection: [`-only-testing:${member.name}`] })));
                        return {
                            file,
                            root: member.at,
                            name: member.name,
                            technology,
                            host: member.host,
                            dependencies: reached.map(rootOf).filter((at) => at !== root),
                            targets: [
                                runTarget(technology, 'test-host', {
                                    ...run,
                                    cache: false,
                                    parallelism: false,
                                    inputs: [...filesets([...shared, ...eligible.flatMap(({ planFile }) => Array.fromNullishOr(planFile)), ...suiteSchemes.map(Struct.get('file'))], true), ...inputsOf(reached), XCODE_VERSION],
                                    dependsOn: [{ projects: [name], target: targetName('build-for-testing') }],
                                    options: selected(hosting),
                                    ...(!Record.isEmptyReadonlyRecord(variants) && { configurations: Record.map(variants, selected) }),
                                    ...resultsOf([hosting.length, ...Record.values(variants).map(Array.length)]),
                                    metadata: { description: `Runs ${member.host} host tests of ${member.name} through the test plans of ${name}`, help: Plugin.help('xcodebuild test-without-building -help', '-quiet') },
                                }),
                            ],
                        };
                    }),
                ];
            });

        // --- [PROJECTS]

        const parts = [...packageParts, ...containerParts];
        const grouped = Record.toEntries(Array.groupBy(parts, Struct.get('root')));
        const conflicts = grouped.filter(([, group]) => group.some(({ name }) => name !== group[0].name)).map(([root, group]) => ({ file: group[0].file, error: new Cause.UnknownError(root, `${root} holds projects named ${group.map(Struct.get('name')).join(' and ')}`) }));
        const legacy = (available ? configFiles : []).filter((file) => basename(file) === 'project.pbxproj' && !configFiles.includes(join(dirname(file), 'project.xcproj'))).map((file) => ({ file, error: new Cause.UnknownError(file, `${file}: no project.xcproj beside it`) }));
        const failures = new Map<string, Error>([...legacy, ...analysis.failures, ...unreadable, ...conflicts].map(({ file, error }) => [file, error] as const));
        const projects = Record.fromIterableWith(grouped, ([root, group]) => {
            const owner = group.find(({ technology }) => technology === 'xcode') ?? group[0];
            const release = owner.release ?? group.find((part) => part.release !== undefined)?.release;
            const cleans = group.flatMap(({ clean }) => Array.fromNullishOr(clean));
            const buildFiles = Array.dedupe(group.flatMap(({ buildFiles: held = [] }) => held));
            const rows = group.flatMap(Struct.get('targets'));
            const inputs = Record.map(
                Array.groupBy(
                    rows.filter(({ verb, target }) => verb !== undefined && target.inputs !== undefined),
                    rowName,
                ),
                (joined) => {
                    const stated = Array.dedupe(joined.flatMap(({ target }) => target.inputs ?? []));
                    const kept = new Set(
                        stated
                            .filter(Predicate.isString)
                            .filter((input) => !input.startsWith('!'))
                            .flatMap(NxWorkspace.ancestorsOrSelf),
                    );
                    return [...stated.filter((input) => !Predicate.isString(input) || !input.startsWith('!') || !kept.has(input.slice(1).replace(/\/\*\*\/\*$/v, ''))), ...APPLE_TOOLCHAIN];
                },
            );
            return [
                root,
                {
                    name: owner.name,
                    metadata: { technologies: Array.dedupe(group.map(Struct.get('technology'))), platforms: PLATFORMS, ...(buildFiles.length > 0 && { buildFiles }), ...(owner.host !== undefined && { host: owner.host }) },
                    ...(release !== undefined && { release: { version: { versionActionsOptions: { ...release } } } }),
                    targets: rows.map((row) => ({ ...row, target: { ...row.target, ...UndefinedOr.match(inputs[rowName(row)], { onUndefined: () => ({}), onDefined: (joined) => ({ inputs: joined }) }) } })),
                    ...(Array.isReadonlyArrayNonEmpty(cleans) && {
                        clean: {
                            ...(cleans.some(({ parallelism }) => parallelism === false) && { parallelism: false }),
                            ...Struct.pick(Array.lastNonEmpty(cleans), ['metadata']),
                            commands: cleans.flatMap(({ commands = [] }) => commands),
                            patterns: cleans.flatMap(({ patterns = [] }) => patterns),
                            cachePatterns: cleans.flatMap(({ cachePatterns = [] }) => cachePatterns),
                        },
                    }),
                },
            ] as const;
        });
        const implicit = [
            ...links.map(({ from, to }) => ({ source: rootOf(from), target: rootOf(to) })),
            ...locals.flatMap((local) => local.targets.map((target) => ({ source: local.root, target: rootOf(target) }))),
            ...parts.flatMap(({ root, dependencies = [] }) => dependencies.map((target) => ({ source: root, target }))),
            ...containers.flatMap(({ root, projects: held, products }) =>
                held
                    .flatMap((at) => packageAt(at).map((local) => [local, products[at]] as const))
                    .filter(([local]) => local.root !== root)
                    .flatMap(([local, names]) => (names === undefined ? local.targets : productTargets(local, names)).map((target) => ({ source: root, target: rootOf(target) }))),
            ),
        ].filter(({ source, target }) => source !== target);
        const edges = Array.dedupeWith(
            implicit.map((edge): RawProjectGraphDependency => ({ ...edge, type: DependencyType.implicit })),
            (left, right) => left.source === right.source && left.target === right.target,
        );
        const nestedManifests = Array.cartesian(
            locals.flatMap(({ file, targets }) => targets.map(({ at }) => ({ file, at }))),
            manifests,
        ).filter(([{ file, at }, inner]) => inner !== file && NxWorkspace.ancestors(inner).includes(at));
        const missing = PLATFORMS.some((supported) => supported === platform) && !available;
        const stated = { projects, edges, warnings: [...(missing && manifests.length > 0 ? [`no project from ${manifests.join(', ')}: no Swift toolchain`] : []), ...newer, ...nestedManifests.map(([{ file }, inner]) => `${inner}: compiled into a target of ${file}, exclude or move it`)] };
        const tracked = {
            sources: [CONTAINERS, '**/xcshareddata/xcschemes/*.xcscheme', ...containers.flatMap(({ inputs, codegen }) => [...inputs.filter(NxWorkspace.isWorkspacePath).map(escapeGlob), ...codegen.flatMap(Struct.get('sources'))]), ...locals.flatMap(Struct.get('sources'))],
            listings: [CONTAINERS, ...sourceGlobs, ...locals.flatMap(Struct.get('listings'))],
            installed: [...reader.installed, ...xcconfigInstalled, ...modules.flatMap(Struct.get('installed'))],
            environment: [...SwiftPackage.environment, 'XCODE_XCCONFIG_FILE'],
        };
        const lead = configFiles.find((file) => !failures.has(file));
        return (file: string) => UndefinedOr.match(failures.get(file), { onDefined: Effect.fail, onUndefined: () => Effect.succeed({ ...(!missing && tracked), ...(file === lead && stated) }) });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
