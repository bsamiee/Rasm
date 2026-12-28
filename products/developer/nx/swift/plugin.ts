import { machine } from 'node:os';
import { basename, dirname, extname, posix, relative, resolve } from 'node:path';
import { DependencyType, escapeGlob, getOutputsForTargetAndConfiguration, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Effect, Glob, Number, Option, Predicate, Record, RegExp, Result, Schema, Struct, UndefinedOr } from 'effect';
import type { SwiftPackage } from '#/swift-package';
import { Xcconfig } from '#/xcconfig';
import { XcodeProject } from '#/xcode-project';

// --- [VALUES] --------------------------------------------------------------------------

const PROJECT_MARKERS = '**/{Package.swift,*.xcodeproj/project.xcproj,*.xcodeproj/project.pbxproj,*.xcworkspace/contents.xcworkspacedata}';
const XCODE_VERSION = { runtime: 'xcodebuild -version' };
const SANITIZERS = { asan: ['-enableAddressSanitizer', 'YES', '-enableUndefinedBehaviorSanitizer', 'YES'], tsan: ['-enableThreadSanitizer', 'YES'] } as const;
const SANITIZED_ALLOWANCE = ['-default-test-execution-time-allowance', '600'] as const;
const RUN_LIMIT = 600;
const CXX_HEADERS = ['.H', '.hh', '.hpp', '.hxx', '.h++'];
const UNCACHED_TIDY_FLAGS = ['@', '-M', '-save-temps', '-fmodule', '-fcxx-modules', '-fimplicit-modules', '-fprebuilt-module-path', '--precompile'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

type LocalPackage = Omit<SwiftPackage, 'targets'> & { readonly packageName: string; readonly root: string; readonly hasScheme: boolean; readonly targets: readonly PackageTarget[] };
type PackageTarget = SwiftPackage['targets'][number] & { readonly root: string };
type PackageNode = LocalPackage | PackageTarget;
type XcodeScheme = Effect.Success<ReturnType<typeof XcodeProject.read>>['containers'][number]['schemes'][number];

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

const isPackagePath = (path: string) => extname(path) !== '.xcodeproj';
const rowName = ({ verb, merge, technology }: Plugin['TargetRow']) => [verb, ...(merge === true ? [technology] : [])].join('--');
const productTargets = ({ products, targets }: LocalPackage, names: readonly string[]) => targets.filter(({ name }) => products.some((product) => names.includes(product.name) && product.targets.includes(name)));
const sanitizerOf = (variant: string | undefined) => (variant !== undefined && variant in SANITIZERS ? variant : undefined);
const joinDefined = (...words: readonly (string | undefined)[]) => words.filter(Predicate.isNotUndefined).join('-');

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: PROJECT_MARKERS,
    options: Options,
    versionActions: true,
    dependencies: ({ projects }) => {
        const consumers = Record.collect(projects, (source, { metadata }) => Option.match(decodeBuildFiles(metadata), { onNone: () => [], onSome: ({ buildFiles }) => buildFiles.map((path) => ({ source, path })) })).flat();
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
        return consumers.flatMap(({ source, path }) => Array.dedupe(producers.filter(({ name, covering, ancestors }) => name !== source && (Glob.match(covering, path) || ancestors.has(path))).map(Struct.get('name'))).map((target): RawProjectGraphDependency => ({ source, target, type: DependencyType.implicit })));
    },
    nodes: Effect.fnUntraced(function* (_missed, context) {
        const { options, workspaceRoot, glob, relativize, executor, targetName, resolveOutput, publish, upgrade, cacheRoot, cores } = context;
        const configFiles = context.configFiles.toSorted();
        const manifests = configFiles.filter((file) => basename(file) === 'Package.swift');
        const { SwiftPackage } = yield* Effect.promise(() => import('#/swift-package'));
        const reader = yield* SwiftPackage.open(context, manifests);
        const containerFiles = reader.available ? configFiles.filter((file) => basename(file) === 'project.xcproj' || (basename(file) === 'contents.xcworkspacedata' && isPackagePath(dirname(dirname(file))))) : [];
        const xcodeCache = posix.join(cacheRoot, 'xcode');
        const xcode = yield* XcodeProject.read(workspaceRoot, containerFiles);
        const xcconfigs = yield* context.env('XCODE_XCCONFIG_FILE').pipe(
            Option.toArray,
            Effect.forEach((file) => Effect.map(Xcconfig.read(workspaceRoot, resolve(workspaceRoot, file)), Struct.get('files'))),
        );
        const [xcconfigOverride, xcconfigInstalled] = Array.partition(xcconfigs.flat(), ({ path }) => Result.liftPredicate(relativize(path), NxWorkspace.isWorkspacePath, () => path));
        const containers = yield* Effect.forEach(
            xcode.containers,
            Effect.fnUntraced(function* (container) {
                const { path, file, schemes, buildFiles } = container;
                const workspace = extname(path) === '.xcworkspace';
                const packaging = Array.dedupe(schemes.filter((scheme) => workspace && scheme.containers.some(isPackagePath)).map(Struct.get('name')));
                const owners = xcode.containers.filter((other) => extname(other.path) === '.xcworkspace' && other.referencedContainers.includes(path));
                const root = workspace ? path : dirname(path);
                const documents = buildFiles.filter((buildFile) => NxWorkspace.isContained(buildFile) && extname(buildFile) === '.icon');
                return {
                    ...container,
                    root,
                    released: !workspace,
                    inputs: [file, ...container.inputs, ...xcconfigOverride],
                    schemes: schemes.filter((scheme) => scheme.containers.length > 0),
                    packages: new Set(
                        schemes
                            .flatMap(Struct.get('containers'))
                            .filter(isPackagePath)
                            .map((packagePath) => resolve(workspaceRoot, packagePath)),
                    ),
                    codegen: yield* Effect.forEach(documents.slice(0, 1), () => context.codegen({ root, technology: 'xcode', module: `${context.pluginName}/icons`, options: { documents } })),
                    name: Predicate.isTupleOf(packaging, 1) ? packaging[0] : basename(path, extname(path)),
                    buildContainer: Predicate.isTupleOf(owners, 1) ? owners[0] : container,
                };
            }),
        );
        const sourceFolders = Array.dedupe(containers.flatMap(Struct.get('buildFiles'))).filter(NxWorkspace.isWorkspacePath);
        const sourceGlobs = sourceFolders.map((folder) => posix.join(escapeGlob(folder), `**/*{.swift,${[...SwiftPackage.clang.extensions].join(',')}}`));
        const sourceFiles = new Map(Array.zip(sourceFolders, sourceGlobs.length > 0 ? yield* glob(sourceGlobs) : []));
        const [packages, unreadable] = yield* Effect.partition(reader.manifests, (file) => Effect.mapError(reader.read(file), (error) => ({ file, error })), { concurrency: 'unbounded' });
        const locals = packages.map((swiftPackage): LocalPackage => {
            const builder = containers.findLast((container) => container.packages.has(resolve(workspaceRoot, swiftPackage.folder)));
            const { name, root } = builder ?? { name: swiftPackage.name, root: swiftPackage.folder };
            return { ...swiftPackage, packageName: swiftPackage.name, name, root, hasScheme: builder !== undefined, targets: swiftPackage.targets.map((target) => ({ ...target, root: target.hasOwnProject ? target.path : root })) };
        });
        const modules = locals.flatMap(Struct.get('targets'));
        const [aliases, direct] = Array.partition(modules, (target) => (target.isSymlink ? Result.succeed(target) : Result.fail(target)));
        const nativeOwners = new Map([...direct, ...aliases].toReversed().flatMap((target) => (target.headerRoot === undefined ? [] : [[target.path, target] as const])));
        const ownsCheck = (target: PackageTarget) => target.headerRoot === undefined || (!target.hasCMakeLists && nativeOwners.get(target.path) === target);
        const rootOf = (node: PackageNode) => ('path' in node ? (nativeOwners.get(node.path)?.root ?? node.root) : node.root);
        const byFolder = new Map(locals.map((local) => [resolve(workspaceRoot, local.folder), local] as const));
        const packageAt = (folder: string) => Array.fromNullishOr(byFolder.get(resolve(workspaceRoot, folder)));
        const links = locals.flatMap((local) => {
            const dependencies = local.localDependencies.flatMap(({ key, path }) => Array.fromNullishOr(byFolder.get(path)).map((owner) => ({ key, owner })));
            const productLinks = Array.cartesian(
                local.targets.flatMap((from) => from.productDependencies.map((use) => ({ from, ...use }))),
                dependencies,
            ).filter(([{ owner }, { key }]) => owner === null || owner.toLowerCase() === key);
            const linkedOwners = new Set(productLinks.map(([, { owner }]) => owner));
            return [
                ...dependencies.filter(({ owner }) => !linkedOwners.has(owner)).map(({ owner }) => ({ from: local, to: owner })),
                ...local.targets.flatMap((from) => local.targets.filter(({ name }) => from.targetDependencies.includes(name)).map((to) => ({ from, to }))),
                ...productLinks.flatMap(([{ from, used }, { owner }]) => productTargets(owner, [used]).map((to) => ({ from, to }))),
            ];
        });
        const { reachable } = Traversal<PackageNode>(
            [...locals, ...modules],
            links.map(({ from, to }) => [from, to] as const),
        );
        const importers = Map.groupBy(
            links.flatMap(({ from, to }) => ('moduleType' in from && from.moduleType === 'SwiftTarget' && 'moduleType' in to && to.moduleType === 'SystemLibraryTarget' ? [{ path: to.path, ...from.importer }] : [])),
            Struct.get('path'),
        );
        const inputsOf = (nodes: readonly PackageNode[]) => nodes.flatMap(Struct.get('inputs'));
        const projectContainers = new Map(containers.filter(Struct.get('released')).map((container) => [container.path, container] as const));
        const compilation = { weight: cores };
        const runTarget = (technology: ProjectPart['technology'] | 'swiftlint', verb: string, target: TargetConfiguration): Plugin['TargetRow'] => ({
            verb,
            technology,
            ...((verb === 'test' || verb === 'test-host') && { toolchain: SwiftPackage.home }),
            merge: verb === 'check' || verb === 'fix',
            target: { executor: executor('run'), ...(verb !== 'fix' && { cache: true }), ...target },
        });

        // --- [PACKAGES]

        const packageParts = locals.flatMap((local): readonly ProjectPart[] => {
            const { file, folder, name, root, packageName, hasScheme, hasBenchmarks, products, targets, requirements, deploymentArguments } = local;
            const technology = 'swift' as const;
            const scratch = SwiftPackage.scratchPath(cacheRoot, folder);
            const releaseProducts = SwiftPackage.binPath(scratch, 'Release');
            const closure = Traversal.from([local], ({ localDependencies }) => localDependencies.flatMap(({ path }) => Array.fromNullishOr(byFolder.get(path))));
            const remote = closure.some(Struct.get('hasRemoteDependencies'));
            const localOwners = Array.dedupe(closure.map(Struct.get('name'))).filter((owner) => owner !== name);
            const resolvedLock = remote ? [NxWorkspace.fileset(folder, 'Package.resolved')] : [];
            const packageInputs = (members: readonly PackageTarget[], from: readonly PackageNode[] = [local]) => [...inputsOf(reachable([...from, ...members])), ...resolvedLock];
            const buildInputs = packageInputs(targets.filter(({ type }) => type !== 'test'));
            const testInputs = packageInputs(targets);
            const releasing = products.some(({ isPublished, dynamic }) => isPublished || dynamic);
            const emittedProducts = products.filter((product) => !product.targets.every((member) => targets.some((target) => target.name === member && target.moduleType === 'SystemLibraryTarget')));
            const cacheable = Array.isReadonlyArrayNonEmpty(emittedProducts) && emittedProducts.every(({ binaries }) => binaries.length > 0) && NxWorkspace.isWorkspacePath(scratch);
            const outputsOf = (configuration: 'Debug' | 'Release') => {
                const bin = SwiftPackage.binPath(scratch, configuration);
                return cacheable ? [...products.flatMap(({ binaries }) => binaries.flatMap((binary) => [binary, `${binary}.dSYM`])).map((artifact) => NxWorkspace.fileset(posix.join(bin, artifact))), ...['*.bundle', '*.framework'].map((bundle) => NxWorkspace.fileset(bin, bundle))] : [];
            };
            const swiftFlags = ['--package-path', folder, '--scratch-path', scratch, ...deploymentArguments, ...(remote ? ['--force-resolved-versions'] : []), SwiftPackage.buildCaching, '--explicit-target-dependency-import-check', 'error', '--no-color-diagnostics', '--disable-index-store'] as const;
            const debugBuild = ['swift', 'build', ...swiftFlags] as const;
            const releaseBuild = [...debugBuild, '--configuration', 'release'] as const;
            const builds = { debug: { commands: [debugBuild], outputs: outputsOf('Debug') }, release: { commands: [releaseBuild], outputs: outputsOf('Release') } };
            const checks = `Checks ${packageName} by building its SwiftPM targets, suites included`;
            const hasTests = targets.some(({ type }) => type === 'test');
            const portableTestTarget = targets.find(({ type, host }) => type === 'test' && host === undefined);
            const hostTargets = hasScheme ? [] : targets.flatMap((target) => (target.type === 'test' && target.host !== undefined ? [{ ...target, host: target.host }] : []));
            const packageTargets: readonly Plugin['TargetRow'][] = [
                ...(hasScheme || hasBenchmarks
                    ? []
                    : [
                          runTarget(technology, 'build', {
                              ...compilation,
                              cache: cacheable,
                              inputs: buildInputs,
                              options: builds.debug,
                              configurations: builds,
                              ...(releasing && { defaultConfiguration: 'release' }),
                              metadata: { description: `Builds ${packageName}${releasing ? ' in release by default' : ''}${cacheable ? ', caching its product files' : ''}`, help: Plugin.help('swift build --help', '--product', products[0]?.name ?? packageName) },
                          }),
                      ]),
                ...(hasScheme || containers.some((container) => container.root === root)
                    ? []
                    : [
                          cacheable && !hasBenchmarks && !hasTests
                              ? { verb: 'check', technology, target: { executor: 'nx:noop', dependsOn: [targetName('build')], inputs: buildInputs, metadata: { description: checks } } }
                              : runTarget(technology, 'check', { ...compilation, inputs: hasTests ? testInputs : buildInputs, options: { commands: [releasing && !hasTests ? releaseBuild : [...debugBuild, ...(hasTests ? ['--build-tests'] : [])]] }, metadata: { description: checks } }),
                      ]),
                ...(hasScheme || hasBenchmarks || portableTestTarget === undefined
                    ? []
                    : [
                          runTarget(technology, 'test', {
                              ...compilation,
                              inputs: testInputs,
                              options: { commands: [['swift', 'test', '--parallel', ...swiftFlags, ...hostTargets.flatMap((target) => ['--skip', `^${RegExp.escape(target.name)}\\.`])]] },
                              metadata: { help: Plugin.help('swift test --help', '--filter', portableTestTarget.name) },
                          }),
                      ]),
                upgrade({
                    technology,
                    inputs: testInputs,
                    ...(localOwners.length > 0 && { dependsOn: [{ projects: localOwners, target: targetName('upgrade'), params: 'forward' as const }] }),
                    options: { commands: [{ executor: executor('upgrade'), options: { packages: [folder], requirements } }] },
                    description: `Moves the remote requirements of ${packageName} to the newest releases their ranges allow and updates Package.resolved`,
                    help: 'swift package update --help',
                }),
            ];
            const scratches = `${Glob.escape(scratch)}*`;
            const clean: Plugin['CleanContribution'] = {
                patterns: [`${scratches}/!(artifacts|checkouts|repositories|workspace-state.json)`],
                cachePatterns: [scratches],
                metadata: { description: `Removes the build artifacts of each build folder of ${packageName}, trait builds included, and under configuration cache each whole build folder, dependency checkouts included` },
            };
            const suites = (hasScheme ? [] : targets).flatMap((target): readonly ProjectPart[] => {
                const { suite } = target;
                const inputs = Array.dedupe(packageInputs([target], []));
                const output = options.outputPath === undefined ? {} : { outputPath: resolveOutput(options.outputPath, target.path, target.name) };
                const row = { technology, toolchain: SwiftPackage.home, ...compilation, inputs };
                return suite === undefined
                    ? []
                    : [
                          {
                              file,
                              name: target.name,
                              root: target.path,
                              technology,
                              host: links.some(({ from, to }) => from === target && 'hasShaders' in to && to.hasShaders) ? 'metal' : target.host,
                              targets: [
                                  runTarget(technology, 'build', {
                                      ...compilation,
                                      cache: false,
                                      inputs,
                                      options: { commands: [[...releaseBuild, '--product', target.name]] },
                                      metadata: { description: `Builds benchmark target ${target.name} of ${packageName} in release`, help: Plugin.help('swift build --help', '--jobs', '4') },
                                  }),
                                  suite.gated
                                      ? Plugin.bench(context, {
                                            ...row,
                                            options: { packagePath: folder, target: target.name, ...output },
                                            configurations: { stacks: { mode: 'stacks' } },
                                            description: `Runs Release benchmark target ${target.name} of ${packageName} via ordo-one/benchmark, comparing it with the merge base`,
                                            help: 'swift package benchmark --help',
                                        })
                                      : Plugin.bench(context, { ...row, options: { packagePath: folder, mode: 'executable', executable: target.name, ...output }, description: `Runs companion executable ${target.name} of ${packageName} in release`, help: 'swift run --help' }),
                              ],
                          },
                      ];
            });
            const members = targets
                .filter((target) => target.name === packageName || (!hasBenchmarks && target.type !== 'test' && ownsCheck(target)))
                .map((target): ProjectPart => {
                    const project = target.name === packageName ? { name, root } : { name: target.name, root: target.path };
                    const reachableNodes = reachable([target]);
                    const includeFlags = Array.dedupe(reachableNodes.flatMap((node) => ('headerRoot' in node ? Array.fromNullishOr(node.headerRoot) : []))).map((dir) => `-I${dir}`);
                    const consumers = target.moduleType === 'SystemLibraryTarget' ? importers.get(target.path) : undefined;
                    const sources = Array.groupBy(target.moduleType === 'ClangTarget' ? target.sources.map((source) => posix.join(target.path, source)) : [], extname);
                    const headers = Array.groupBy(target.headers, extname);
                    const units = Record.map(SwiftPackage.clang.languages, ({ extensions }) => extensions.flatMap((extension) => sources[extension] ?? []));
                    const objcxx = units['objective-c++'].length > 0;
                    const views = { c: true, 'objective-c': objcxx || units['objective-c'].length > 0, 'c++': !objcxx || units['c++'].length > 0, 'objective-c++': objcxx };
                    const languages = { c: { filter: [], declarations: headers['.h'] ?? [] }, cxx: { filter: [`--header-filter=(^|/)${RegExp.escape(target.path)}/`], declarations: CXX_HEADERS.flatMap((extension) => headers[extension] ?? []) } } as const;
                    const invocations = Record.collect(SwiftPackage.clang.languages, (dialect, { language, flags }) => {
                        const { filter, declarations } = languages[language];
                        const declared = target.compilerFlags[language];
                        const configurations = consumers === undefined ? [declared] : Array.dedupe(consumers.map((consumer) => SwiftPackage.clang.compilerFlags(language, [...declared, ...consumer.flags])));
                        return configurations.flatMap((configuration) => {
                            const args = [...flags, ...includeFlags, ...configuration];
                            const modular = args.lastIndexOf('-fmodules') > args.lastIndexOf('-fno-modules');
                            const argumentsForUnit = modular && !args.some((flag) => flag.startsWith('-fmodule-name=')) ? [...args, `-fmodule-name=${target.name}`] : args;
                            return [
                                { files: units[dialect], filter, flags: argumentsForUnit },
                                { files: views[dialect] ? declarations : [], filter, flags: [...argumentsForUnit, '-x', `${dialect}-header`] },
                            ].filter(({ files }) => files.length > 0);
                        });
                    }).flat();
                    const lint = (isCached: boolean, ...extraFlags: readonly string[]) =>
                        invocations.map(({ files, filter, flags }): Array.NonEmptyReadonlyArray<string> => {
                            const argv = ['clang-tidy', '--experimental-custom-checks', '--allow-enabling-analyzer-alpha-checkers', '--checks=custom-*', '--quiet', ...filter, ...extraFlags, ...files, '--', ...flags] as const;
                            return isCached && !flags.some((flag) => UNCACHED_TIDY_FLAGS.some((prefix) => flag.startsWith(prefix))) ? ['clang-tidy-cache', ...argv] : argv;
                        });
                    const lintConfigs = Array.dedupe([target.path, ...Array.fromNullishOr(target.headerRoot)].flatMap(NxWorkspace.ancestorsOrSelf)).map((directory) => NxWorkspace.fileset(directory, '.clang-tidy'));
                    const clangTidyTargets =
                        invocations.length === 0 || !ownsCheck(target)
                            ? []
                            : [
                                  runTarget('swift', 'check', {
                                      inputs: [...Array.dedupe([...inputsOf(reachableNodes), ...(consumers?.flatMap(Struct.get('inputs')) ?? [])]), ...lintConfigs, { runtime: 'clang-tidy --version' }, { runtime: `xcrun --sdk ${SwiftPackage.sdk} clang --version | head -n 1` }],
                                      options: { sdk: SwiftPackage.sdk, commands: [], checks: lint(true) },
                                  }),
                                  runTarget('swift', 'fix', { options: { sdk: SwiftPackage.sdk, commands: lint(false, '--fix', '--warnings-as-errors=-*') } }),
                              ];
                    const { plist } = target;
                    const delivery = Array.fromNullishOr(target.product).flatMap((product): readonly Plugin['TargetRow'][] => {
                        const signedProduct = { command: [...releaseBuild, '--product', product], sign: ['codesign', '--force', '--options', 'runtime', ...target.entitlements.flatMap((entitlements) => ['--entitlements', entitlements])], executable: posix.join(releaseProducts, product) };
                        const inputs = packageInputs(productTargets(local, [product]).filter(({ type }) => type !== 'test'));
                        const productDir = options.outputPath === undefined ? releaseProducts : posix.join(resolveOutput(options.outputPath, project.root, project.name), 'products', product);
                        const outputs = [NxWorkspace.fileset(posix.join(productDir, `${product}.zip`))];
                        return [
                            ...(products.some((candidate) => candidate.isPublished && candidate.name === product)
                                ? []
                                : [{ verb: 'install', technology, target: { executor: executor('install'), ...compilation, inputs, options: { products: [{ ...signedProduct, name: product }] }, metadata: { help: Plugin.help('swift build --help', '--jobs', '4') } } }]),
                            ...Array.fromNullishOr(plist).map((plistPath) => ({
                                verb: 'pack',
                                release: true,
                                technology,
                                target: {
                                    executor: executor('pack'),
                                    ...compilation,
                                    cache: true,
                                    inputs: [NxWorkspace.fileset(plistPath), ...inputs, { env: 'ASC_API_KEY_ID' }],
                                    options: { products: [{ ...signedProduct, outputPath: productDir }], outputs },
                                    configurations: { release: { release: true, outputs } },
                                    metadata: { help: Plugin.help('man ditto', '--norsrc') },
                                },
                            })),
                        ];
                    });
                    return { file, technology, ...project, targets: [...clangTidyTargets, ...delivery], ...(target.product !== undefined && plist !== undefined && { release: { manifest: relative(project.root, plist) } }) };
                });
            return [
                { file, name, root, technology, clean, targets: packageTargets },
                ...members,
                ...hostTargets.map((target): ProjectPart => ({
                    file,
                    name: target.name,
                    root: target.path,
                    technology,
                    host: target.host,
                    dependencies: [root],
                    targets: [
                        runTarget(technology, 'test-host', {
                            cache: false,
                            parallelism: false,
                            ...compilation,
                            inputs: testInputs,
                            options: { commands: [['swift', 'test', ...swiftFlags, '--filter', `^${RegExp.escape(target.name)}\\.`]] },
                            metadata: { description: `Runs ${target.host} host tests of ${target.name} through ${packageName}`, help: Plugin.help('swift test --help', '--verbose') },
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
                const { path, file, schemes, root, name, buildContainer, codegen, released } = container;
                const containerCache = posix.join(xcodeCache, name);
                const derivedData = posix.join(containerCache, 'DerivedData');
                const technology = 'xcode' as const;
                const output = options.outputPath === undefined ? undefined : resolveOutput(options.outputPath, root, name);
                const firstScheme = buildContainer.path === path ? schemes[0] : undefined;
                const isWorkspace = extname(buildContainer.path) === '.xcworkspace';
                const lock = posix.join(buildContainer.path, isWorkspace ? '' : 'project.xcworkspace', 'xcshareddata', 'swiftpm', 'Package.resolved');
                const flags = [isWorkspace ? '-workspace' : '-project', buildContainer.path, '-skipMacroValidation', '-skipPackagePluginValidation'] as const;
                const stateIn = (folder: string) => ['-derivedDataPath', folder] as const;
                const invokeIn = (folder: string, action: string, scheme: string, ...extraFlags: readonly string[]): Array.NonEmptyReadonlyArray<string> => [
                    'xcodebuild',
                    action,
                    ...flags,
                    ...stateIn(folder),
                    '-onlyUsePackageVersionsFromResolvedFile',
                    '-IDEBuildingContinueBuildingAfterErrors=YES',
                    '-scheme',
                    scheme,
                    ...extraFlags,
                ];
                const invoke = (action: string, scheme: string, ...extraFlags: readonly string[]) => invokeIn(derivedData, action, scheme, ...extraFlags);
                const destination = ['-destination', `platform=macOS,arch=${machine()},variant=macos`] as const;
                const generic = ['-destination', 'generic/platform=macOS'] as const;

                const scopeOf = (entries: XcodeScheme['testables'], files: readonly string[]) => {
                    const projects = Traversal.from(
                        [...entries.map(Struct.get('container')), ...(released ? [path] : [])].flatMap((projectPath) => Array.fromNullishOr(projectContainers.get(projectPath))),
                        ({ referencedContainers }) => referencedContainers.flatMap((projectPath) => Array.fromNullishOr(projectContainers.get(projectPath))),
                    );
                    const entryNodes = entries.flatMap((entry) => packageAt(entry.container).flatMap((local) => [local, ...local.targets.filter((member) => member.name === entry.target), ...productTargets(local, [entry.target])]));
                    const productNodes = projects.flatMap(({ packageProducts }) => Record.collect(packageProducts, (packagePath, names) => packageAt(packagePath).flatMap((local) => [local, ...productTargets(local, names)])).flat());
                    return { projects, files, members: reachable([...entryNodes, ...productNodes]) };
                };
                const scopeFor = (action: keyof XcodeScheme['actions'], actionSchemes = schemes) =>
                    scopeOf(
                        actionSchemes.flatMap(({ actions }) => actions[action]),
                        actionSchemes.map(Struct.get('file')),
                    );
                const buildScope = scopeFor('build');
                const checkScope = scopeFor('analyze');
                const archiveScope = scopeFor(
                    'archive',
                    schemes.filter(({ archive }) => archive !== undefined),
                );
                const testSchemes = schemes.filter(Struct.get('hasTests'));
                const scopes = [buildScope, checkScope, scopeFor('test', testSchemes), archiveScope];
                const schemePackages = Array.dedupe(scopes.flatMap(Struct.get('members'))).filter((node): node is LocalPackage => 'packageName' in node);
                const packageLock = schemePackages[0] === undefined ? undefined : posix.join(schemePackages[0].folder, 'Package.resolved');
                const sharedFiles = [file, buildContainer.file, lock, ...container.inputs.filter((input) => extname(input) !== '.xctestplan'), ...Array.fromNullishOr(packageLock)];
                const filesets = (files: readonly string[]) => files.filter(NxWorkspace.isContained).map((filePath) => NxWorkspace.fileset(filePath));
                const inputsFor = ({ projects, files, members }: ReturnType<typeof scopeOf>, isTested = false): NonNullable<TargetConfiguration['inputs']> => [
                    ...projects.flatMap((project) => [...NxWorkspace.filesIn(project.root), ...(isTested ? [] : [`!${NxWorkspace.fileset(project.root, '**/*.xctestplan')}`])]),
                    ...filesets([...sharedFiles, ...projects.flatMap(Struct.get('inputs')).filter((input) => extname(input) !== '.xctestplan'), ...files]),
                    ...inputsOf(members),
                    ...projects
                        .flatMap(({ buildFiles, scriptFiles }) => [...buildFiles, ...scriptFiles])
                        .filter(NxWorkspace.isContained)
                        .flatMap((buildFile) => [escapeGlob(buildFile), posix.join(escapeGlob(buildFile), '**/*')])
                        .flatMap((pattern) => [posix.join('{workspaceRoot}', pattern), { dependentTasksOutputFiles: pattern }]),
                    XCODE_VERSION,
                ];
                const buildInputs = inputsFor(buildScope);

                const codegenTargets = codegen.map(() => targetName('codegen'));
                const buildDependencies = [...(released ? [`^${targetName('build')}`, `^${targetName('codegen')}`] : []), ...codegenTargets];
                const dependsOn = buildDependencies.length > 0 ? { dependsOn: buildDependencies } : {};
                const syncGenerators = schemes.some((scheme) => scheme.containers.every(isPackagePath)) ? { syncGenerators: [executor('package-schemes')] } : {};
                const run = { ...compilation, cache: xcconfigInstalled.length === 0, ...syncGenerators };
                const configurationFlags = Record.fromIterableWith(container.configurations, (configuration) => [configuration, ['-configuration', configuration]] as const);
                const launches = Array.dedupe(schemes.flatMap(({ launchConfiguration }) => Array.fromNullishOr(launchConfiguration)));
                const launchDefaults = Predicate.isTupleOf(launches, 1) ? { defaultConfiguration: launches[0].toLowerCase() } : {};
                const configurationOf = (action: keyof XcodeScheme['configurations']) => schemes[0]?.configurations[action] ?? 'Debug';
                const logOf = (configuration: string) => posix.join(derivedData, 'Logs', `${configuration}.log`);
                const logOptions = (configuration: string) => (options.swiftlint === undefined ? {} : { compilerLog: logOf(configuration) });
                const builds = schemes.map((scheme) => invoke('build', scheme.name, ...destination));
                const analyses = (extraFlags: readonly string[]) => schemes.map((scheme) => invoke('analyze', scheme.name, ...destination, ...extraFlags));
                const lint = (configuration: string, sources: readonly string[], refresh: { readonly folders: readonly string[]; readonly commands?: readonly Array.NonEmptyReadonlyArray<string>[] }) => ({
                    checks: Array.fromNullishOr(options.swiftlint).flatMap((config) => (sources.length === 0 ? [] : [['swiftlint', 'analyze', '--quiet', '--config', config, '--compiler-log-path', logOf(configuration), ...sources]])),
                    compilerLog: logOf(configuration),
                    ...(sources.length > 0 && { refresh }),
                });
                const lintInputs = Array.fromNullishOr(options.swiftlint).flatMap((config) => [NxWorkspace.fileset(config), { runtime: 'swiftlint version' }]);
                const compiledFiles = checkScope.projects
                    .flatMap(Struct.get('buildFiles'))
                    .flatMap((buildFile) => [buildFile, ...(sourceFiles.get(buildFile) ?? [])])
                    .filter(NxWorkspace.isContained);
                const appSources = released && options.swiftlint !== undefined ? Array.dedupe(compiledFiles.filter((source) => extname(source) === '.swift')).toSorted() : [];
                const lintTargets =
                    released || options.swiftlint === undefined
                        ? []
                        : checkScope.members.flatMap((member) => {
                              const sources = 'moduleType' in member && member.moduleType === 'SwiftTarget' ? member.sources.filter((source) => extname(source) === '.swift').map((source) => posix.join(member.path, source)) : [];
                              return 'moduleType' in member && sources.length > 0 ? [{ member, sources }] : [];
                          });
                const hasAnalysis = compiledFiles.some((source) => SwiftPackage.clang.extensions.has(extname(source))) || (!released && checkScope.members.some((member) => 'moduleType' in member && member.moduleType === 'ClangTarget')) || appSources.length > 0 || lintTargets.length > 0;
                const analysisOptions = (configuration: string, extraFlags: readonly string[] = []) => ({ commands: analyses(extraFlags), ...lint(configuration, appSources, { folders: [] }) });

                const tests = testSchemes.flatMap((scheme) =>
                    (scheme.plans.length === 0 ? [{ name: undefined, file: undefined, default: true, codeCoverage: false, entries: scheme.testables }] : scheme.plans).map((plan) => {
                        const hosted = plan.entries.flatMap((entry) => packageAt(entry.container).flatMap(({ targets }) => targets.filter((member) => member.name === entry.target && member.type === 'test' && member.host !== undefined)));
                        const bundle = joinDefined(scheme.name, plan.name);
                        return { scheme: scheme.name, plan: plan.name, planFile: plan.file, primary: plan.default, codeCoverage: plan.codeCoverage ?? false, entries: plan.entries, hosted, bundle, product: bundle, selection: Array.empty<string>() };
                    }),
                );
                type Row = (typeof tests)[number];
                const portable = (rows: readonly Row[]) =>
                    rows.flatMap((row) => (row.hosted.length > 0 && row.hosted.length === row.entries.length ? [] : [{ ...row, product: joinDefined(row.product, row.hosted.length > 0 ? 'portable' : undefined), selection: row.hosted.map((member) => `-skip-testing:${member.name}`) }]));
                const byPlan = (rows: readonly Row[]) => Array.groupBy(rows, ({ plan = '' }) => plan.toLowerCase());
                const [primary, secondary] = Array.partition(tests, (row) => (row.primary ? Result.succeed(row) : Result.fail(row)));
                const plans = Record.filter(Record.map(byPlan(secondary), portable), (rows) => rows.length > 0);
                const defaults = Array.match(portable(primary), { onNonEmpty: (rows): readonly Row[] => rows, onEmpty: () => Record.values(plans).flat() });
                const productsOf = (product: string, variant?: string) => posix.join(containerCache, 'Products', `${joinDefined(product, variant)}.xctestproducts`);
                const planArguments = (plan: string | undefined) => (plan === undefined ? [] : ['-testPlan', plan]);
                const runTests = (rows: readonly Row[], variant?: string) => ({
                    commands: [],
                    checks: rows.map(({ product, plan, selection }): Array.NonEmptyReadonlyArray<string> => [
                        'xcodebuild',
                        'test-without-building',
                        ...destination,
                        '-testProductsPath',
                        productsOf(product, variant),
                        ...planArguments(plan),
                        ...selection,
                        ...(sanitizerOf(variant) === undefined ? [] : SANITIZED_ALLOWANCE),
                    ]),
                    ...(sanitizerOf(variant) === undefined && { timeLimit: RUN_LIMIT }),
                    ...(output !== undefined && { results: rows.map(({ bundle }) => posix.join(output, 'results', `${joinDefined(bundle, variant)}.xcresult`)), stage: posix.join(containerCache, 'Results') }),
                });
                const buildTests = (rows: readonly Row[], extraFlags: readonly string[] = [], variant?: string) => {
                    const distinctRows = Array.dedupeWith(rows, (left, right) => left.product === right.product);
                    const sanitizer = sanitizerOf(variant);
                    return {
                        commands: distinctRows.map(({ scheme, plan, product, codeCoverage }) => invokeIn(joinDefined(derivedData, sanitizer, codeCoverage ? 'coverage' : undefined), 'build-for-testing', scheme, ...destination, '-testProductsPath', productsOf(product, variant), ...planArguments(plan), ...extraFlags)),
                        ...(sanitizer === undefined && distinctRows.every(({ codeCoverage }) => !codeCoverage) && logOptions(variant ?? configurationOf('test'))),
                    };
                };
                const testOptions = (rows: readonly Row[], extraFlags?: readonly string[], variant?: string) => ({ ...runTests(rows, variant), ...buildTests(rows, extraFlags, variant) });
                const resultsOf = (sizes: Array.NonEmptyReadonlyArray<number>) => (output === undefined ? {} : { outputs: Array.makeBy(Array.max(sizes, Number.Order), (index) => `{options.results.${index}}`) });
                const testInputs = (rows: readonly Row[]) => {
                    const rowSchemes = schemes.filter((scheme) => rows.some((row) => row.scheme === scheme.name));
                    return inputsFor(scopeOf([...rowSchemes.flatMap(Struct.get('buildForTesting')), ...rows.flatMap(Struct.get('entries'))], [...rowSchemes.map(Struct.get('file')), ...rows.flatMap(({ planFile }) => Array.fromNullishOr(planFile))]), true);
                };
                const hostedTests = tests.filter(({ hosted }) => hosted.length > 0);
                const testCounts: Array.NonEmptyReadonlyArray<number> = [defaults.length, ...Record.values(plans).map(Array.length)];

                const installation = output === undefined ? posix.join(containerCache, 'Installation', name) : posix.join(output, 'installation');
                const installable = schemes.flatMap((scheme) =>
                    Array.fromNullishOr(scheme.archive).map(({ configuration, feed }) => {
                        const install = (buildConfiguration: string, target: readonly string[]) => ({ command: invoke('install', scheme.name, ...target, '-configuration', buildConfiguration), folder: posix.join(installation, scheme.name, buildConfiguration) });
                        const archivePath = posix.join(output ?? '', 'archives', scheme.name, `${scheme.name}.xcarchive`);
                        return {
                            feed,
                            install: install(configuration, generic),
                            launched: Array.fromNullishOr(scheme.launchConfiguration).map((buildConfiguration) => ({ configuration: buildConfiguration.toLowerCase(), install: install(buildConfiguration, destination) })),
                            archive: { command: invoke('archive', scheme.name, ...generic, '-archivePath', archivePath, '-configuration', configuration), path: archivePath, folder: posix.join(output ?? '', 'packages', scheme.name) },
                        };
                    }),
                );
                const archives = output === undefined ? [] : installable.map(Struct.get('archive'));
                const feeds = Array.dedupe(archives.length > 0 && released ? installable.flatMap(({ feed }) => Array.fromNullishOr(feed)) : []);
                const archiveInputs = installable.length > 0 ? inputsFor(archiveScope) : [];
                const packageProjects = Array.dedupe(schemePackages.map(Struct.get('name'))).filter((projectName) => projectName !== name);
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
                                  options: { commands: builds, ...logOptions(configurationOf('build')) },
                                  configurations: Record.mapEntries(configurationFlags, (buildFlags, variant) => [variant.toLowerCase(), { commands: builds.map((argv) => [...argv, ...buildFlags]), ...logOptions(variant) }]),
                                  ...launchDefaults,
                                  metadata: { description: 'Builds each shared scheme for the architecture of this Mac only', help: Plugin.help('xcodebuild build -help', '-quiet') },
                              }),
                          ]),
                    ...(hasAnalysis
                        ? [
                              runTarget(technology, 'check', {
                                  ...run,
                                  inputs: [...inputsFor(checkScope), ...(appSources.length > 0 ? lintInputs : [])],
                                  ...dependsOn,
                                  options: analysisOptions(configurationOf('analyze')),
                                  configurations: Record.mapEntries(configurationFlags, (buildFlags, variant) => [variant.toLowerCase(), analysisOptions(variant, buildFlags)]),
                                  ...launchDefaults,
                                  metadata: { description: `Analyzes each shared scheme for the architecture of this Mac only${appSources.length > 0 ? ', then runs the SwiftLint analyzer rules over the compiler invocation of its sources' : ''}`, help: Plugin.help('xcodebuild analyze -help', '-quiet') },
                              }),
                          ]
                        : []),
                    ...(lintTargets.length > 0 ? [{ verb: 'check', target: { dependsOn: ['...', { projects: lintTargets.map(({ member }) => member.name), target: targetName('check', 'swiftlint') }] } }] : []),
                    ...Array.fromNullishOr(firstScheme).map((scheme) =>
                        upgrade({
                            technology,
                            parallelism: false,
                            inputs: buildInputs,
                            ...(packageProjects.length > 0 && { dependsOn: [{ projects: packageProjects, target: targetName('upgrade'), params: 'forward' as const }] }),
                            options: { commands: [{ executor: executor('upgrade'), options: { containers: [{ lock, ...(packageLock !== undefined && { packageLock }), resolve: ['xcodebuild', '-resolvePackageDependencies', ...flags, ...stateIn(derivedData), '-scheme', scheme.name] }] } }] },
                            description: packageLock === undefined ? `Moves Package.resolved of ${name} to the newest releases its requirements allow` : `Links Package.resolved of ${name} to ${packageLock}, then resolves its packages`,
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
                                  options: testOptions(defaults),
                                  ...resultsOf(testCounts),
                                  configurations: { ...Record.mapEntries({ ...configurationFlags, ...SANITIZERS }, (buildFlags, variant) => [variant.toLowerCase(), testOptions(defaults, buildFlags, variant)]), ...Record.map(plans, (rows) => testOptions(rows)) },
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
                                      dependsOn: buildDependencies,
                                      inputs: archiveInputs,
                                      options: { commands: installable.map(Struct.get('install')), ...(output !== undefined && { symbols: posix.join(output, 'dSYMs') }) },
                                      configurations: Record.map(Array.groupBy(installable.flatMap(Struct.get('launched')), Struct.get('configuration')), (rows) => ({ commands: rows.map(Struct.get('install')) })),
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
                                  dependsOn: buildDependencies,
                                  options: { commands: archives.map(Struct.get('command')), outputs: archives.map((archive) => NxWorkspace.fileset(archive.path)) },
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
                                      inputs: [{ dependentTasksOutputFiles: '**/*' }, ...Array.fromNullishOr(options.exportOptions).map((plistPath) => NxWorkspace.fileset(plistPath)), { env: 'ASC_API_KEY_ID' }, XCODE_VERSION],
                                      options: { archives: archives.map((archive) => ({ path: archive.path, outputPath: archive.folder })), outputs: archives.map(({ folder }) => NxWorkspace.fileset(folder, '*.zip')), ...Struct.pick(options, ['exportOptions']) },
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
                const installationPatterns = installable.length > 0 ? [Glob.escape(installation)] : [];
                const clean: Plugin['CleanContribution'] =
                    firstScheme === undefined
                        ? { patterns: installationPatterns, metadata: { description: `Removes the declared outputs and installation folder of ${name}` } }
                        : {
                              parallelism: false,
                              commands: [{ command: invoke('clean', firstScheme.name), when: ['xcodebuild', '-version'] }],
                              patterns: [Glob.escape(posix.join(containerCache, 'Products')), ...installationPatterns],
                              cachePatterns: [Glob.escape(containerCache)],
                              metadata: { description: `Removes the build folders of every scheme of ${buildContainer.path} and its installation folder, and under configuration cache the DerivedData and test products of this checkout`, help: Plugin.help('xcodebuild clean -help', '-quiet') },
                          };
                return [
                    {
                        file,
                        root,
                        name,
                        technology,
                        targets,
                        clean: firstScheme === undefined && installationPatterns.length === 0 ? undefined : clean,
                        release: released && archives.length > 0 ? { manifest: relative(root, file), feed: feeds[0] } : undefined,
                        buildFiles: Array.dedupe(scopes.flatMap(({ projects }) => projects.flatMap(({ buildFiles, scriptFiles }) => [...buildFiles, ...scriptFiles]))).filter(NxWorkspace.isContained),
                    },
                    ...lintTargets.map(({ member, sources }): ProjectPart => {
                        const members = reachable([member]);
                        const folders = members.flatMap((node) => ('moduleType' in node && node.moduleType === 'SwiftTarget' ? [node.path] : []));
                        return {
                            file,
                            root: member.path,
                            name: member.name,
                            technology,
                            targets: [
                                runTarget('swiftlint', 'check', {
                                    ...run,
                                    weight: 1,
                                    inputs: [...inputsFor({ ...checkScope, members }), ...lintInputs],
                                    dependsOn: [{ projects: [name], target: targetName('check', technology) }],
                                    options: { commands: [], ...lint(configurationOf('analyze'), sources, { folders, commands: analyses([]) }) },
                                    metadata: { description: `Runs the SwiftLint analyzer rules over the compiler invocation of ${member.name}`, help: Plugin.help('swiftlint analyze --help', '--quiet') },
                                }),
                            ],
                        };
                    }),
                    ...Array.dedupe(tests.flatMap(Struct.get('hosted'))).map((member): ProjectPart => {
                        const eligible = tests.filter(({ hosted }) => hosted.includes(member));
                        const defaultRows = eligible.filter(Struct.get('primary'));
                        const hosting = defaultRows.length > 0 ? defaultRows : eligible;
                        const variants = byPlan(Array.difference(eligible, hosting));
                        const reachableNodes = reachable([member]);
                        const memberTests = (rows: readonly Row[]) => runTests(rows.map((row) => ({ ...row, bundle: joinDefined(row.bundle, member.name), selection: [`-only-testing:${member.name}`] })));
                        return {
                            file,
                            root: member.path,
                            name: member.name,
                            technology,
                            host: member.host,
                            dependencies: reachableNodes.map(rootOf).filter((dependencyRoot) => dependencyRoot !== root),
                            targets: [
                                runTarget(technology, 'test-host', {
                                    ...run,
                                    cache: false,
                                    parallelism: false,
                                    inputs: [...filesets([...sharedFiles, ...eligible.flatMap(({ planFile }) => Array.fromNullishOr(planFile)), ...testSchemes.map(Struct.get('file'))]), ...inputsOf(reachableNodes), XCODE_VERSION],
                                    dependsOn: [{ projects: [name], target: targetName('build-for-testing') }],
                                    options: memberTests(hosting),
                                    ...(!Record.isEmptyReadonlyRecord(variants) && { configurations: Record.map(variants, memberTests) }),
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
        const partsByRoot = Record.toEntries(Array.groupBy(parts, Struct.get('root')));
        const conflicts = partsByRoot.filter(([, group]) => group.some(({ name }) => name !== group[0].name)).map(([root, group]) => ({ file: group[0].file, error: new Cause.UnknownError(root, `${root} holds projects named ${group.map(Struct.get('name')).join(' and ')}`) }));
        const legacy = (reader.available ? configFiles : []).filter((file) => basename(file) === 'project.pbxproj' && !configFiles.includes(posix.join(dirname(file), 'project.xcproj'))).map((file) => ({ file, error: new Cause.UnknownError(file, `${file}: no project.xcproj beside it`) }));
        const failures = new Map<string, Error>([...legacy, ...xcode.failures, ...unreadable, ...conflicts].map(({ file, error }) => [file, error] as const));
        const projects = Record.fromIterableWith(partsByRoot, ([root, group]) => {
            const owner = group.find(({ technology }) => technology === 'xcode') ?? group[0];
            const release = owner.release ?? group.find((part) => part.release !== undefined)?.release;
            const cleans = group.flatMap(({ clean }) => Array.fromNullishOr(clean));
            const buildFiles = Array.dedupe(group.flatMap((part) => part.buildFiles ?? []));
            const rows = group.flatMap(Struct.get('targets'));
            const inputs = Record.map(
                Array.groupBy(
                    rows.filter(({ verb, target }) => verb !== undefined && target.inputs !== undefined),
                    rowName,
                ),
                (sharedRows) => {
                    const rowInputs = Array.dedupe(sharedRows.flatMap(({ target }) => target.inputs ?? []));
                    const includedPaths = new Set(
                        rowInputs
                            .filter(Predicate.isString)
                            .filter((input) => !input.startsWith('!'))
                            .flatMap(NxWorkspace.ancestorsOrSelf),
                    );
                    return [...rowInputs.filter((input) => !Predicate.isString(input) || !input.startsWith('!') || !includedPaths.has(input.slice(1).replace(/\/\*\*\/\*$/v, ''))), ...SwiftPackage.toolchainInputs];
                },
            );
            return [
                root,
                {
                    name: owner.name,
                    metadata: { technologies: Array.dedupe(group.map(Struct.get('technology'))), platforms: SwiftPackage.platforms, ...(buildFiles.length > 0 && { buildFiles }), ...(owner.host !== undefined && { host: owner.host }) },
                    ...(release !== undefined && { release: { version: { versionActionsOptions: { ...release } } } }),
                    targets: rows.map((row) => ({ ...row, platforms: SwiftPackage.platforms, target: { ...row.target, ...UndefinedOr.match(inputs[rowName(row)], { onUndefined: () => ({}), onDefined: (rowInputs) => ({ inputs: rowInputs }) }) } })),
                    clean: cleans,
                },
            ] as const;
        });
        const implicit = [
            ...links.map(({ from, to }) => ({ source: rootOf(from), target: rootOf(to) })),
            ...locals.flatMap((local) => local.targets.map((target) => ({ source: local.root, target: rootOf(target) }))),
            ...parts.flatMap(({ root, dependencies = [] }) => dependencies.map((target) => ({ source: root, target }))),
            ...containers.flatMap(({ root, referencedContainers, packageProducts }) =>
                referencedContainers
                    .flatMap((containerPath) => packageAt(containerPath).map((local) => [local, packageProducts[containerPath]] as const))
                    .filter(([local]) => local.root !== root)
                    .flatMap(([local, names]) => (names === undefined ? local.targets : productTargets(local, names)).map((target) => ({ source: root, target: rootOf(target) }))),
            ),
        ].filter(({ source, target }) => source !== target);
        const edges = Array.dedupeWith(
            implicit.map((edge): RawProjectGraphDependency => ({ ...edge, type: DependencyType.implicit })),
            (left, right) => left.source === right.source && left.target === right.target,
        );
        const nestedManifests = Array.cartesian(
            locals.flatMap(({ file, targets }) => targets.map(({ path }) => ({ file, path }))),
            manifests,
        ).filter(([{ file, path }, inner]) => inner !== file && NxWorkspace.ancestors(inner).includes(path));
        const missing = SwiftPackage.isSupported && !reader.available;
        const inference = { projects, edges, warnings: [...(missing && manifests.length > 0 ? [`no project from ${manifests.join(', ')}: no Swift toolchain`] : []), ...reader.warnings, ...nestedManifests.map(([{ file }, inner]) => `${inner}: compiled into a target of ${file}, exclude or move it`)] };
        const trackedPaths = {
            sources: [PROJECT_MARKERS, '**/xcshareddata/xcschemes/*.xcscheme', ...containers.flatMap(({ inputs, codegen }) => [...inputs.filter(NxWorkspace.isWorkspacePath).map(escapeGlob), ...codegen.flatMap(Struct.get('sources'))]), ...locals.flatMap(Struct.get('sources'))],
            listings: [PROJECT_MARKERS, ...sourceGlobs, ...locals.flatMap(Struct.get('listings'))],
            installed: [...reader.installed, ...(missing ? ['/Applications/Xcode.app', '/Library/Developer/CommandLineTools'] : []), ...xcconfigInstalled, ...modules.flatMap(Struct.get('installed')), ...containers.flatMap(({ codegen }) => codegen.flatMap(Struct.get('installed')))],
            environment: [...SwiftPackage.environment, 'XCODE_XCCONFIG_FILE'],
            executables: reader.executables,
        };
        const reportingFile = configFiles.find((file) => !failures.has(file));
        return (file: string) => UndefinedOr.match(failures.get(file), { onDefined: Effect.fail, onUndefined: () => Effect.succeed({ ...trackedPaths, ...(file === reportingFile && inference) }) });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
