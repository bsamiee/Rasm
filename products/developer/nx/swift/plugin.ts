import { basename, dirname, extname, isAbsolute, join, posix, relative, resolve } from 'node:path';
import { env, platform } from 'node:process';
import { pathToFileURL } from 'node:url';
import { DependencyType, escapeGlob, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { hashFile, hashObject, quoteShellArg } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Config, ConfigProvider, Effect, FileSystem, Function, Glob, Graph, Match, Option, Order, Predicate, Record, RegExp, Result, Schema, SemVer, Struct, UndefinedOr } from 'effect';
import { BenchMode } from '#/executors/bench/mode';
import { Metal } from '#/metal';
import type { SwiftPackage } from '#/swift-package';

// --- [TYPES] ---------------------------------------------------------------------------

type DescribedPackage = ReturnType<typeof describePackage>;
type PackageGraphNode = DescribedPackage | DescribedPackage['targets'][number];

interface CleanPart {
    readonly commands?: readonly Array.NonEmptyReadonlyArray<string>[];
    readonly cwd?: string;
    readonly cacheCommands?: readonly Array.NonEmptyReadonlyArray<string>[];
    readonly cachePatterns?: readonly string[];
    readonly parallelism?: boolean;
    readonly metadata?: TargetConfiguration['metadata'];
}

type TargetPart = ReturnType<Plugin<Options>['publish']>;

interface ProjectPart {
    readonly file: string;
    readonly root: string;
    readonly name: string;
    readonly technology: 'swift' | 'xcode';
    readonly targets: readonly TargetPart[];
    readonly manifest?: string | undefined;
    readonly feed?: string | undefined;
    readonly buildFiles?: readonly string[];
    readonly clean?: CleanPart | undefined;
    readonly hosted?: { readonly host: typeof METAL_HOST; readonly runner: string };
    readonly bench?: { readonly host: typeof METAL_HOST | undefined };
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const METAL_HOST = 'metal' as const;
const BENCH_HOSTS: Record.ReadonlyRecord<string, typeof METAL_HOST> = { Metal: METAL_HOST, MetalFX: METAL_HOST };
const XCODE_GLOB = '**/{*.xcodeproj/project.xcproj,*.xcodeproj/project.pbxproj,*.xcworkspace/contents.xcworkspacedata}';
const XCODE_AUX_GLOB = '**/*.{xcscheme,xcconfig,xctestplan,entitlements,plist}';
const APPLE_TOOLCHAIN = [{ runtime: 'xcrun swift-frontend -print-target-info | plutil -extract compilerVersion raw - && xcrun --sdk macosx --show-sdk-build-version && uname -sm' }, { env: 'DEVELOPER_DIR' }, { env: 'TOOLCHAINS' }] as const;
const APPLE_CLANG_RUNTIME = { runtime: 'xcrun --sdk macosx clang --version | head -n 1' } as const;
const SANITIZERS = { asan: ['-enableAddressSanitizer', 'YES', '-enableUndefinedBehaviorSanitizer', 'YES'], tsan: ['-enableThreadSanitizer', 'YES'] } as const;
const SPARKLE_CREDENTIALS = ['SPARKLE_ED_PRIVATE_KEY', 'SPARKLE_FEED_BUCKET', 'RCLONE_S3_ENDPOINT', 'RCLONE_S3_ACCESS_KEY_ID', 'RCLONE_S3_SECRET_ACCESS_KEY'] as const;
const GRAPH_ENVIRONMENT = [...Metal.environment.map(Struct.get('env')), 'XCODE_XCCONFIG_FILE', 'CACHE_DIR'];
const STANDARD_FLAG = /^--?std=/u;
const C_FAMILY_SOURCES = [
    { extensions: ['.c'], language: 'c', flags: [] },
    { extensions: ['.m'], language: 'c', flags: ['-fobjc-arc', '-fmodules'] },
    { extensions: ['.C', '.cc', '.cp', '.cpp', '.cxx', '.c++', '.cppm', '.ixx'], language: 'cxx', flags: [] },
    { extensions: ['.mm'], language: 'cxx', flags: ['-fobjc-arc', '-fmodules', '-fno-cxx-modules'] },
] as const;
const CXX_HEADERS = ['.H', '.hh', '.hpp', '.hxx', '.h++'];
const CLANG_HEADER_GLOB = `**/*{.h,${CXX_HEADERS.join(',')}}`;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        ...Struct.Record(['outputPath', 'exportOptions', 'metalConfig', 'baselinesPath', 'ledgerPath'], Schema.optionalKey(Schema.NonEmptyString)),
        ...Struct.Record(['metalIncludes', 'metalHeaders', 'metalChecks'], Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey)),
    }),
) {}

const PackageFiles = Schema.fromJsonString(Schema.Struct({ files: Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }));

class AnalyzerScheme extends Schema.Opaque<AnalyzerScheme>()(
    Schema.Struct({
        name: Schema.String,
        file: Schema.String,
        containers: Schema.Array(Schema.String),
        actions: Schema.Struct(Struct.Record(['build', 'analyze', 'test', 'archive'], Schema.Array(Schema.Struct({ container: Schema.String, target: Schema.String })))),
        plans: Schema.Array(Schema.Struct({ name: Schema.String, default: Schema.Boolean })),
        tests: Schema.Boolean,
        launch: Schema.optionalKey(Schema.String),
        archive: Schema.optionalKey(Schema.Struct({ configuration: Schema.String, feed: Schema.optionalKey(Schema.String) })),
    }),
) {}

class AnalyzerContainer extends Schema.Opaque<AnalyzerContainer>()(
    Schema.Struct({
        path: Schema.String,
        schemes: Schema.Array(AnalyzerScheme),
        configurations: Schema.Array(Schema.String),
        inputs: Schema.Array(Schema.String),
        projects: Schema.Array(Schema.String),
        products: Schema.Record(Schema.String, Schema.Array(Schema.String)),
        buildFiles: Schema.Array(Schema.String),
    }),
) {}

class AnalyzerReport extends Schema.Opaque<AnalyzerReport>()(
    Schema.Struct({
        containers: Schema.Array(AnalyzerContainer),
        failures: Schema.Record(Schema.String, Schema.String),
    }),
) {}

const AnalyzerReportJson = Schema.fromJsonString(AnalyzerReport);

const BuildFilesMetadata = Schema.Struct({
    technologies: Schema.Array(Schema.String),
    buildFiles: Schema.Array(Schema.String),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PATHS]

const isPackagePath = (at: string) => extname(at) !== '.xcodeproj';

// --- [SWIFT_PACKAGES]

const usesBenchmarkPlugin = (pluginUsages: SwiftPackage['dumped']['targets'][number]['pluginUsages']) => (pluginUsages ?? []).some(({ plugin }) => plugin?.[0] === 'BenchmarkPlugin');

const describePackage = ({
    file,
    decoded: { described, dumped },
    files,
    packageManifest,
    bundled,
    builder,
    options,
    metal,
    relativize,
}: {
    readonly file: string;
    readonly decoded: SwiftPackage;
    readonly files: readonly string[];
    readonly packageManifest: readonly string[];
    readonly bundled: readonly string[];
    readonly builder: { readonly name: string; readonly root: string } | undefined;
    readonly options: Options;
    readonly metal: ReturnType<typeof Metal.groups>;
    readonly relativize: (at: string) => string;
}) => {
    const folder = dirname(file);
    const { name, root } = builder ?? { name: described.name, root: folder };
    const stated = new Map(dumped.targets.map((target) => [target.name, target] as const));
    const standards = { c: dumped.cLanguageStandard, cxx: dumped.cxxLanguageStandard };
    const isBenchmarkPackage = dumped.targets.some(({ pluginUsages }) => usesBenchmarkPlugin(pluginUsages));
    const executables = dumped.products.filter(({ type }) => 'executable' in type);
    const shading = new Set(described.targets.filter(({ path }) => metal.some((group) => group.root === join(folder, path) && group.units.length > 0)).map(Struct.get('name')));
    const targets = described.targets.map(({ resources = [], ...target }) => {
        const at = join(folder, target.path);
        const shaderInputs = metal.flatMap((group) =>
            group.root === at
                ? [
                      Metal.version,
                      ...Metal.environment,
                      ...Array.fromNullishOr(options.metalConfig).map((config) => NxWorkspace.fileset(config)),
                      ...group.units.filter(NxWorkspace.isWorkspacePath).map((entry) => NxWorkspace.fileset(entry)),
                      ...group.headers.filter(NxWorkspace.isWorkspacePath).map((pattern) => posix.join('{workspaceRoot}', pattern)),
                  ]
                : [],
        );
        const { exclude = [], dependencies = [], publicHeadersPath = 'include', settings = [], pluginUsages = null } = stated.get(target.name) ?? {};
        const plugins = pluginUsages ?? [];
        const owners = Array.groupBy(
            dependencies.flatMap(({ product }) => Array.fromNullishOr(product)),
            ([used]) => used,
        );
        const debugSettings = settings.filter(({ condition: { config = 'debug', platformNames = [] } = {} }) => config === 'debug' && (platformNames.length === 0 || platformNames.includes('macos')));
        const flagsFor = (language: 'c' | 'cxx') =>
            debugSettings.filter(({ tool }) => tool === language).flatMap(({ kind: { define, headerSearchPath, unsafeFlags } }) => [...Array.fromNullishOr(define).map(({ value }) => `-D${value}`), ...Array.fromNullishOr(headerSearchPath).map(({ value }) => `-I${join(at, value)}`), ...(unsafeFlags?.value ?? [])]);
        const c = flagsFor('c');
        const cxx = flagsFor('cxx');
        const nonStandard = (flag: string) => !STANDARD_FLAG.test(flag);
        const compilerFlags = Record.map({ c, cxx }, (flags, language) => [
            ...(language === 'cxx' ? c.filter(nonStandard) : []),
            ...flags.filter(nonStandard),
            ...Array.fromNullishOr(flags.findLast((flag) => STANDARD_FLAG.test(flag)) ?? UndefinedOr.map(target.module_type === 'SystemLibraryTarget' ? undefined : (standards[language] ?? undefined), (standard) => `-std=${standard}`)),
        ]);
        const headerRoot = Match.value(target.module_type).pipe(
            Match.when('ClangTarget', () => join(at, publicHeadersPath)),
            Match.when('SystemLibraryTarget', () => at),
            Match.orElse(Function.constUndefined),
        );
        const headerInputs = Array.dedupe(debugSettings.flatMap(({ kind: { headerSearchPath } }) => Array.fromNullishOr(headerSearchPath).map(({ value }) => join(at, value))))
            .filter(NxWorkspace.isWorkspacePath)
            .flatMap((dir) =>
                Array.match(Array.dedupe(metal.filter((group) => group.includes.includes(dir)).flatMap((group) => group.headers.filter((pattern) => pattern.startsWith(`${dir}/`)))), {
                    onEmpty: () => [NxWorkspace.fileset(dir, '**/*.{h,hh,hpp,hxx,inl,ipp,modulemap,apinotes,tpp}')],
                    onNonEmpty: Array.map((pattern) => posix.join('{workspaceRoot}', pattern)),
                }),
            );
        const excluded = (plugins.length === 0 ? exclude : []).map((row) => join(at, row)).filter((path) => headerRoot === undefined || !NxWorkspace.isContained(relative(headerRoot, path)));
        const suite = isBenchmarkPackage && target.type === 'executable';
        return {
            ...target,
            resources: resources.map(({ path }) => relativize(path)),
            at,
            root: suite || !(isBenchmarkPackage || target.type === 'test' || target.name === described.name) ? at : root,
            bench: suite ? { gated: usesBenchmarkPlugin(plugins), linked: settings.flatMap(({ tool, kind: { linkedFramework } }) => (tool === 'linker' ? Array.fromNullishOr(linkedFramework).flatMap(({ value }) => Array.fromNullishOr(BENCH_HOSTS[value])) : []))[0] } : undefined,
            product: !isBenchmarkPackage && target.type === 'executable' ? executables.findLast(({ targets: members }) => members.includes(target.name))?.name : undefined,
            plist: bundled.find((held) => held === join(at, 'Info.plist')),
            entitlements: bundled.filter((held) => held === join(at, `${target.name}.entitlements`)),
            uses: target.product_dependencies.flatMap((used) => (owners[used] ?? [[used, null]]).map(([, owner]) => ({ used, owner }))),
            headerRoot,
            host: target.type === 'test' && target.target_dependencies.some((used) => shading.has(used)) ? METAL_HOST : undefined,
            pluginUsages: plugins,
            headers: Array.fromNullishOr(headerRoot).map((dir) => `-I${dir}`),
            compilerFlags,
            inputs: [NxWorkspace.fileset(at, '**/*'), ...(resources.some(({ path }) => extname(path) === '.md') ? [] : [`!${NxWorkspace.fileset(at, '**/*.md')}`]), ...excluded.flatMap((row) => [`!${NxWorkspace.fileset(row)}`, `!${NxWorkspace.fileset(row, '**/*')}`]), ...headerInputs, ...shaderInputs],
        };
    });
    const requirements = described.dependencies
        .flatMap(({ url, requirement }) => Array.cartesian(Array.fromNullishOr(url), requirement?.range ?? []))
        .filter(([url, range]) => !isAbsolute(url) && [SemVer.bumpMajor, SemVer.bumpMinor].some((bump) => SemVer.equals(range.upper_bound, bump(SemVer.release(range.lower_bound)))))
        .map(([url, { lower_bound: from }]) => ({ package: folder, url, from: SemVer.format(from) }));
    const locals = dumped.dependencies.flatMap(({ fileSystem = [] }) => fileSystem).map(({ identity, path, nameForTargetDependencyResolutionOnly }) => ({ key: (nameForTargetDependencyResolutionOnly ?? identity).toLowerCase(), path }));
    const inputs = ['Package.swift', 'Package@swift-*.swift', '.swiftpm/configuration/*.json'].map((entry) => NxWorkspace.fileset(folder, entry));
    return { file, folder, name, root, title: described.name, built: builder !== undefined, isBenchmarkPackage, platforms: described.platforms, products: described.products, published: files, packageManifest, targets, requirements, locals, inputs };
};

const findProductTargets = ({ products, targets }: DescribedPackage, names: readonly string[]) => targets.filter(({ name }) => products.some((product) => names.includes(product.name) && product.targets.includes(name)));

const linkedTargets = (local: DescribedPackage, products?: readonly string[]) => (products === undefined ? local.targets : findProductTargets(local, products));

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/{Package.swift,*.xcodeproj/project.xcproj,*.xcodeproj/project.pbxproj,*.xcworkspace/contents.xcworkspacedata}',
    options: Options,
    versionActions: true,
    hooks: {
        preTasksExecution: (options, { affectedFiles, workspaceRoot }) =>
            platform === 'darwin' && options.metalConfig !== undefined
                ? Effect.gen(function* () {
                      const [base, head] = yield* Effect.all([Config.withDefault(Config.String('NX_METAL_BASE'), ''), Config.withDefault(Config.String('NX_HEAD'), 'HEAD').parse(ConfigProvider.fromEnv({ preserveEmptyStrings: true }))]);
                      const selected =
                          affectedFiles ??
                          (base.length === 0
                              ? null
                              : yield* Effect.tryPromise({
                                    try: () => import('nx/src/utils/command-line-utils').then(({ parseFiles }) => parseFiles({ base, head })).then(Struct.get('files')),
                                    catch: (cause) => new Cause.UnknownError(cause, 'Failed to determine changed Metal inputs'),
                                }));
                      env[Metal.scope.env] = yield* Schema.encodeEffect(Metal.files)(selected === null ? null : Array.dedupe(selected.map((file) => NxWorkspace.relativize(workspaceRoot, resolve(workspaceRoot, file)))).toSorted());
                  })
                : Effect.void,
    },
    dependencies: ({ projects }) => {
        const consumers = Record.collect(projects, (name, data) =>
            Schema.decodeUnknownOption(BuildFilesMetadata)(data.metadata).pipe(
                Option.filter(({ technologies, buildFiles }) => technologies.includes('xcode') && buildFiles.length > 0),
                Option.map(({ buildFiles }) => buildFiles.map((at) => ({ source: name, at }))),
                Option.getOrElse(Array.empty<{ readonly source: string; readonly at: string }>),
            ),
        ).flat();
        return Array.match(consumers, {
            onEmpty: () => Promise.resolve(Array.empty<RawProjectGraphDependency>()),
            onNonEmpty: (list) =>
                import('@nx/devkit').then(({ getOutputsForTargetAndConfiguration }) => {
                    const outputs = Record.collect(projects, (name, data) =>
                        Record.collect(
                            Record.filter(data.targets ?? {}, ({ outputs: targetOutputs }) => targetOutputs !== undefined),
                            (target, { configurations = {} }) =>
                                [{}, ...Record.keys(configurations).map((configuration) => ({ configuration }))]
                                    .flatMap((selected) => getOutputsForTargetAndConfiguration({ project: name, target, ...selected }, {}, { name, type: 'lib', data }))
                                    .filter((output) => !output.startsWith('!'))
                                    .map((output) => ({ name, output, covering: Glob.make(`${output}{,/**}`, { dot: true }) })),
                        ).flat(),
                    ).flat();
                    return list.flatMap(({ source, at }) =>
                        Array.dedupe(outputs.filter(({ name, output, covering }) => name !== source && (Glob.match(covering, at) || NxWorkspace.ancestorsOrSelf(output).includes(at))).map(Struct.get('name'))).map((target): RawProjectGraphDependency => ({ source, target, type: DependencyType.implicit })),
                    );
                }),
        });
    },
    nodes: (_missed, context) =>
        platform === 'darwin'
            ? Effect.gen(function* () {
                  const { options, workspaceRoot, configFiles, glob, relativize, executor, targetName, resolveOutput, publish } = context;
                  const fs = yield* FileSystem.FileSystem;
                  const allFiles = new Set(configFiles);
                  const manifests = configFiles.filter((file) => basename(file) === 'Package.swift').toSorted();
                  const legacy = configFiles.filter((file) => basename(file) === 'project.pbxproj' && !allFiles.has(join(dirname(file), 'project.xcproj')));
                  const containers = configFiles.filter((file) => basename(file) === 'project.xcproj' || (basename(file) === 'contents.xcworkspacedata' && isPackagePath(dirname(dirname(file))))).toSorted();
                  const marker = (containerPath: string) => containers.find((file) => dirname(file) === containerPath) ?? containerPath;
                  const [{ machine }, { run }, { hashMultiGlobWithWorkspaceContext }, { Analyzer }, { SwiftPackage }] = yield* Effect.all(
                      [
                          Effect.promise(() => import('node:os')),
                          Effect.tryPromise({ try: () => import('@rasm/process/child/run'), catch: (cause) => new Cause.UnknownError(cause, 'Failed to load @rasm/process/child/run') }),
                          Effect.promise(() => import('nx/src/utils/workspace-context')),
                          Effect.promise(() => import('#/analyzer')),
                          Effect.promise(() => import('#/swift-package')),
                      ],
                      { concurrency: 'unbounded' },
                  );
                  const shaderPatterns = options.metalChecks ?? [];
                  const [reader, environment, xcconfig, scratchOf, bundledGlob, metalGlobs] = yield* Effect.all(
                      [
                          SwiftPackage.open(workspaceRoot, manifests),
                          Metal.configuration,
                          Config.option(Config.String('XCODE_XCCONFIG_FILE')).pipe(Config.map(Option.filter((value) => value.length > 0))),
                          SwiftPackage.scratch,
                          glob(['**/{Info.plist,*.entitlements}']),
                          shaderPatterns.length > 0 ? glob(shaderPatterns) : Effect.succeed(Array.empty<readonly string[]>()),
                      ],
                      { concurrency: 'unbounded' },
                  );
                  const bundled = bundledGlob[0] ?? [];
                  const validationFiles = Array.dedupe(metalGlobs.flat());
                  const xcodeOutcome = yield* Array.isReadonlyArrayEmpty(containers)
                      ? Effect.succeed({ _tag: 'Skipped' as const })
                      : Effect.gen(function* () {
                            yield* reader.developer.pipe(
                                Effect.fromOption,
                                Effect.flatMap((dev) => fs.access(join(dev, 'usr', 'bin', 'xcodebuild'))),
                                Effect.mapError(() => new Cause.NoSuchElementError('xcodebuild absent')),
                            );
                            const { binary, source } = yield* Analyzer();
                            const sources = Option.toArray(source)
                                .map(relativize)
                                .filter(NxWorkspace.isWorkspacePath)
                                .map((folder) => posix.join(escapeGlob(folder), Analyzer.sources));
                            const [sourceHash = ''] = yield* Effect.tryPromise({
                                try: () => hashMultiGlobWithWorkspaceContext(workspaceRoot, [[XCODE_GLOB, XCODE_AUX_GLOB]]),
                                catch: (cause) => new Cause.UnknownError(cause, 'Failed to hash Xcode container inputs'),
                            });
                            const report = yield* NxWorkspace.cache({ workspaceRoot, name: 'rasm-nx-swift-xcode', schema: AnalyzerReportJson })
                                .read({ containers }, hashObject([sourceHash, hashFile(binary)]), Effect.map(run([binary, 'analyze', ...containers], { cwd: workspaceRoot }), Struct.get('stdout')))
                                .pipe(Effect.catchTag('SchemaError', ({ message }) => new Cause.NoSuchElementError(`nx-swift-analyzer report unreadable: ${message}`)));
                            return { _tag: 'Analyzed' as const, installed: Array.isReadonlyArrayEmpty(sources) ? [binary] : [], report, sources };
                        }).pipe(Effect.catchIf(Cause.isNoSuchElementError, ({ message }) => Effect.succeed({ _tag: 'Missing' as const, warning: `no Xcode target from ${containers.join(', ')}: ${message}` })));
                  const analyzerMissing = xcodeOutcome._tag === 'Missing';
                  const analyzer = xcodeOutcome._tag === 'Analyzed' ? xcodeOutcome : { installed: Array.empty<string>(), sources: Array.empty<string>(), report: AnalyzerReport.make({ containers: [], failures: {} }) };
                  const building = (containerPath: string) => {
                      const workspaces = analyzer.report.containers.filter((container) => extname(container.path) === '.xcworkspace' && container.projects.includes(containerPath));
                      return Predicate.isTupleOf(workspaces, 1) ? workspaces[0].path : containerPath;
                  };
                  const settings = Option.toArray(xcconfig).map((at) => relativize(resolve(workspaceRoot, at)));
                  const xcodeCacheable = settings.every(NxWorkspace.isWorkspacePath);
                  const extraInputs = [...settings, ...Array.fromNullishOr(options.metalConfig).map((at) => relativize(resolve(workspaceRoot, at)))];
                  const analyzedContainers = analyzer.report.containers.map((container) => {
                      const { path, schemes } = container;
                      const listing = extname(path) === '.xcworkspace';
                      const packaging = Array.dedupe(schemes.filter((scheme) => listing && scheme.containers.some(isPackagePath)).map(Struct.get('name')));
                      const held = analyzer.report.containers.filter((other) => building(other.path) === path).flatMap(Struct.get('schemes'));
                      const documents = container.buildFiles.filter((at) => NxWorkspace.isContained(at) && extname(at) === '.icon');
                      return {
                          ...container,
                          inputs: [...container.inputs, ...extraInputs],
                          documents,
                          masters: Array.dedupe(documents.map(() => join(dirname(path), 'icons'))),
                          schemes: schemes.filter((scheme) => scheme.containers.length > 0),
                          packages: schemes
                              .flatMap(Struct.get('containers'))
                              .filter(isPackagePath)
                              .map((at) => resolve(workspaceRoot, at)),
                          file: marker(path),
                          root: listing ? path : dirname(path),
                          name: Predicate.isTupleOf(packaging, 1) ? packaging[0] : basename(path, extname(path)),
                          built: building(path),
                          located: held.find((scheme) => scheme.containers.some(Predicate.not(isPackagePath)))?.name,
                      };
                  });
                  const xcodeFailures = Record.toEntries(analyzer.report.failures).map(([containerPath, reason]) => [marker(containerPath), new Cause.UnknownError(containerPath, reason)] as const);
                  const packageEntries = Array.isReadonlyArrayEmpty(reader.installed)
                      ? []
                      : yield* Effect.forEach(
                            manifests,
                            (file) =>
                                Effect.gen(function* () {
                                    const described = yield* reader.read(file);
                                    const packageManifest = Array.fromNullishOr(NxWorkspace.findManifest(pathToFileURL(join(workspaceRoot, file))))
                                        .map(relativize)
                                        .filter(NxWorkspace.isContained);
                                    const files = yield* Effect.forEach(packageManifest, (at) =>
                                        fs.readFileString(join(workspaceRoot, at)).pipe(
                                            Effect.flatMap(Schema.decodeEffect(PackageFiles)),
                                            Effect.map(({ files: entries }) => entries.map((entry) => posix.join(posix.dirname(at), entry))),
                                        ),
                                    );
                                    return { file, ...described, files: files.flat(), packageManifest };
                                }).pipe(
                                    Effect.result,
                                    Effect.map((entry) => [file, entry] as const),
                                ),
                            { concurrency: 'unbounded' },
                        );
                  const metal =
                      options.metalConfig === undefined
                          ? []
                          : Metal.groups(
                                workspaceRoot,
                                packageEntries.flatMap(([, result]) => Result.match(result, { onFailure: () => [], onSuccess: (entry) => [entry] })),
                                { probes: validationFiles, includes: options.metalIncludes ?? [], headers: options.metalHeaders ?? [] },
                            );
                  const [describedPackages, packageFailures] = Array.partition(packageEntries, ([file, result]) =>
                      Result.match(result, {
                          onFailure: (error) => Result.fail([file, error] as const),
                          onSuccess: (entry) =>
                              Result.succeed(
                                  describePackage({
                                      ...entry,
                                      bundled,
                                      builder: analyzedContainers.findLast(({ packages }) => packages.includes(resolve(workspaceRoot, dirname(file)))),
                                      options,
                                      metal,
                                      relativize,
                                  }),
                              ),
                      }),
                  );
                  const packageListings = new Map(packageEntries.flatMap(([file, entry]) => Result.match(entry, { onFailure: () => [], onSuccess: ({ listings }) => [[file, listings] as const] })));
                  const moduleTargets = describedPackages.flatMap(Struct.get('targets'));
                  const systemPaths = Array.dedupe(moduleTargets.filter(({ module_type }) => module_type === 'SystemLibraryTarget').map(Struct.get('at')));
                  const realSystemPaths = new Map(
                      yield* Effect.forEach(
                          systemPaths,
                          (at) =>
                              fs.realPath(join(workspaceRoot, at)).pipe(
                                  Effect.map(relativize),
                                  Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(at)),
                                  Effect.map((real) => [at, NxWorkspace.isWorkspacePath(real) ? real : at] as const),
                              ),
                          { concurrency: 'unbounded' },
                      ),
                  );
                  const hasNativeAliases = realSystemPaths.entries().some(([at, real]) => at !== real);
                  const systemRootOf = (at: string) => realSystemPaths.get(at) ?? at;
                  const cmakeMarkers = Array.dedupe([...realSystemPaths.values()]).map((at) => escapeGlob(join(at, 'CMakeLists.txt')));
                  const cmakeRoots = new Set((yield* cmakeMarkers.length > 0 ? glob(cmakeMarkers) : Effect.succeed(Array.empty<readonly string[]>())).flat().map((file) => dirname(file)));
                  const ownedSystemTargets = Array.groupBy(
                      moduleTargets.filter(({ module_type }) => module_type === 'SystemLibraryTarget'),
                      ({ at }) => systemRootOf(at),
                  );
                  const systemOwner = (real: string) => ownedSystemTargets[real]?.find(({ at }) => at === real) ?? ownedSystemTargets[real]?.[0];
                  const rootOf = (node: PackageGraphNode) => {
                      const real = 'module_type' in node && node.module_type === 'SystemLibraryTarget' ? systemRootOf(node.at) : undefined;
                      return UndefinedOr.match(real, { onUndefined: () => node.root, onDefined: (at) => (cmakeRoots.has(at) ? at : (systemOwner(at)?.root ?? node.root)) });
                  };
                  const ownsNativeCheck = (target: (typeof moduleTargets)[number]) => target.module_type !== 'SystemLibraryTarget' || (!cmakeRoots.has(systemRootOf(target.at)) && systemOwner(systemRootOf(target.at)) === target);
                  const clangHeaderRoots = Array.dedupe(moduleTargets.filter(ownsNativeCheck).flatMap(({ headerRoot }) => Array.fromNullishOr(headerRoot).map(systemRootOf)));
                  const clangHeaderGlobs = clangHeaderRoots.map((dir) => join(escapeGlob(dir), CLANG_HEADER_GLOB));
                  const clangHeaderResults = yield* clangHeaderGlobs.length > 0 ? glob(clangHeaderGlobs) : Effect.succeed(Array.empty<readonly string[]>());
                  const clangHeadersByRoot = new Map(Array.zip(clangHeaderRoots, clangHeaderResults));
                  const required = yield* Config.withDefault(Config.Boolean('NX_SWIFT_REQUIRE_PROJECT_GRAPH'), false);
                  const unavailable = [
                      ...(Array.isReadonlyArrayEmpty(reader.installed) && manifests[0] !== undefined ? [[manifests[0], `no project from ${manifests.join(', ')}: no Swift toolchain`] as const] : []),
                      ...(xcodeOutcome._tag === 'Missing' && containers[0] !== undefined ? [[containers[0], xcodeOutcome.warning] as const] : []),
                  ];
                  const warningPairs: readonly (readonly [string, string])[] = [
                      ...unavailable,
                      ...Array.cartesian(
                          describedPackages.flatMap(({ file, targets }) => targets.map(({ at }) => ({ file, at }))),
                          manifests,
                      )
                          .filter(([{ file, at }, inner]) => inner !== file && NxWorkspace.ancestors(inner).includes(at))
                          .map(([{ file }, inner]) => [file, `${inner}: compiled into a target of ${file}, exclude or move it`] as const),
                  ];
                  const warningsByFile = Array.groupBy(warningPairs, ([file]) => file);
                  const warningsFor = (file: string) => (warningsByFile[file] ?? []).map(([, message]) => message);
                  const placed = new Map(describedPackages.map((local) => [resolve(workspaceRoot, local.folder), local] as const));
                  const links = describedPackages.flatMap((local) => {
                      const held = local.locals.flatMap(({ key, path }) => Array.fromNullishOr(placed.get(path)).map((owner) => ({ key, owner })));
                      const uses = local.targets.flatMap((from) => from.uses.map((use) => ({ from, ...use })));
                      const used = Array.cartesian(uses, held).filter(([{ owner }, { key }]) => owner === null || owner.toLowerCase() === key);
                      return [
                          ...held.map(({ owner }) => ({ file: local.file, from: local, to: owner, type: DependencyType.static as const, sourceFile: local.file })),
                          ...local.targets.flatMap((from) => local.targets.filter(({ name }) => from.target_dependencies.includes(name)).map((to) => ({ file: local.file, from, to, type: DependencyType.implicit as const }))),
                          ...used.flatMap(([{ from, used: product }, { owner }]) => findProductTargets(owner, [product]).map((to) => ({ file: local.file, from, to, type: DependencyType.implicit as const }))),
                      ];
                  });
                  const nodes: readonly PackageGraphNode[] = [...describedPackages, ...describedPackages.flatMap(({ targets }) => targets)];
                  const targetManifests = new Map(describedPackages.flatMap(({ targets, inputs }) => targets.map((target) => [target, inputs] as const)));
                  const graph = Graph.fromSnapshot({ type: 'directed', nodes: nodes.map((data, index) => ({ index, data })), edges: links.map(({ from, to }, index) => ({ index, source: nodes.indexOf(from), target: nodes.indexOf(to), data: undefined })) });
                  const owned = describedPackages.flatMap((local) => local.targets.filter(({ root }) => root !== local.root).map((to) => ({ file: local.file, from: local, to, type: DependencyType.implicit as const })));
                  const edgesByFile = new Map(
                      Record.toEntries(Array.groupBy([...links, ...owned], Struct.get('file'))).map(([file, rows]) => [
                          file,
                          Array.dedupeWith(
                              rows.map((row): RawProjectGraphDependency => ({ ...Struct.omit(row, ['from', 'to', 'file']), source: rootOf(row.from), target: rootOf(row.to) })).filter(({ source, target }) => source !== target),
                              (left, right) => left.source === right.source && left.target === right.target,
                          ),
                      ]),
                  );
                  const reach = (start: readonly PackageGraphNode[]) => [...graph.pipe(Graph.dfs({ start: start.map((node) => nodes.indexOf(node)) }), Graph.values)];
                  const inputsOf = (node: PackageGraphNode) => [...node.inputs, ...('at' in node && realSystemPaths.has(node.at) && systemRootOf(node.at) !== node.at ? [NxWorkspace.fileset(systemRootOf(node.at), '**/*')] : [])];
                  const shaded = new Set(metal.flatMap(({ root, units }) => (root !== undefined && units.length > 0 ? [root] : [])));
                  const packageAt = (at: string) => Array.fromNullishOr(placed.get(resolve(workspaceRoot, at)));
                  const packageClosure = (roots: readonly DescribedPackage[]) => reach(roots).filter((node): node is DescribedPackage => !('type' in node));
                  const buildMembers = (local: DescribedPackage, products?: readonly string[]) => reach([local, ...linkedTargets(local, products).filter(({ type }) => type !== 'test')]);
                  const nativeProjects = new Map(analyzedContainers.filter(({ path }) => !isPackagePath(path)).map((container) => [container.path, container] as const));
                  const nativeClosure = (paths: readonly string[], seen: ReadonlySet<string> = new Set()): readonly (typeof analyzedContainers)[number][] => {
                      const selected = Array.dedupe(paths)
                          .filter((at) => !seen.has(at))
                          .flatMap((at) => Array.fromNullishOr(nativeProjects.get(at)));
                      return selected.length === 0 ? [] : [...selected, ...nativeClosure(selected.flatMap(Struct.get('projects')), seen.union(new Set(selected.map(Struct.get('path')))))];
                  };
                  const allParts = [
                      ...describedPackages.flatMap((local) => {
                          const { file, folder, name, root, title, built, isBenchmarkPackage, platforms, products, published, targets, requirements, inputs } = local;
                          const shipped = products.filter((product) => published.some((entry) => Glob.match(Glob.make(entry), join(SwiftPackage.products(join(folder, '.build'), 'Release'), product.name)))).map(Struct.get('name'));
                          const scratch = relativize(resolve(workspaceRoot, Array.isReadonlyArrayEmpty(shipped) ? scratchOf(folder) : join(folder, '.build')));
                          const debugProducts = SwiftPackage.products(scratch, 'Debug');
                          const releaseProducts = SwiftPackage.products(scratch, 'Release');
                          const buildTarget = targetName('build');
                          const runExecutor = executor('run');
                          const resolvedLock = NxWorkspace.fileset(folder, 'Package.resolved');
                          const buildInputs = [...buildMembers(local).flatMap(inputsOf), resolvedLock];
                          const testInputs = [...reach([local, ...targets]).flatMap(inputsOf), resolvedLock];
                          const whole = Array.isReadonlyArrayNonEmpty(products) && products.every(({ type }) => 'executable' in type) && targets.every(({ resources }) => resources.length === 0);
                          const listOutputs = (bin: string) => (whole && NxWorkspace.isWorkspacePath(bin) ? products.map((product) => NxWorkspace.fileset(join(bin, product.name))) : []);
                          const suite = targets.find(({ type }) => type === 'test');
                          const located = ['--package-path', folder, '--scratch-path', scratch] as const;
                          const pinned = [...located, '--force-resolved-versions', '--no-color-diagnostics', '--disable-index-store'] as const;
                          const buildCmd = ['swift', 'build', ...pinned] as const;
                          const releaseCmd = [...buildCmd, '--configuration', 'release'] as const;
                          const hasContainer = analyzedContainers.some((container) => container.root === root);
                          const macosVersion = Array.match(platforms.filter((entry) => entry.name.toLowerCase() === 'macos').map(Struct.get('version')), {
                              onEmpty: Function.constUndefined,
                              onNonEmpty: Array.max((left, right) => Order.Number(left.localeCompare(right, undefined, { numeric: true }), 0)),
                          });
                          const macosFlag = macosVersion === undefined ? [] : [`-mmacosx-version-min=${macosVersion}`];
                          const packageTargets: TargetPart[] = [
                              ...(built
                                  ? []
                                  : [
                                        {
                                            verb: 'build',
                                            technology: 'swift' as const,
                                            target: {
                                                executor: runExecutor,
                                                cache: true,
                                                inputs: buildInputs,
                                                options: { runs: [buildCmd], outputs: listOutputs(debugProducts) },
                                                configurations: { release: { runs: [releaseCmd], outputs: listOutputs(releaseProducts) } },
                                                ...(Array.isReadonlyArrayNonEmpty(shipped) && { defaultConfiguration: 'release' }),
                                                metadata: {
                                                    description: `Builds ${title}, caching its products where every one is an executable and no target holds resources`,
                                                    help: { command: 'swift build --help', example: { args: ['--product', products[0]?.name ?? title] } },
                                                },
                                            },
                                        },
                                        ...(hasContainer
                                            ? []
                                            : [
                                                  {
                                                      verb: 'check',
                                                      technology: 'swift' as const,
                                                      target: {
                                                          executor: runExecutor,
                                                          cache: true,
                                                          dependsOn: [buildTarget],
                                                          inputs: buildInputs,
                                                          options: { runs: [] },
                                                          metadata: { description: `Checks ${title} by building its SwiftPM targets` },
                                                      },
                                                  },
                                              ]),
                                        ...(suite === undefined
                                            ? []
                                            : [
                                                  {
                                                      verb: 'test',
                                                      technology: 'swift' as const,
                                                      target: {
                                                          executor: runExecutor,
                                                          cache: true,
                                                          dependsOn: [buildTarget],
                                                          inputs: testInputs,
                                                          options: { runs: [['swift', 'test', ...pinned]] },
                                                          metadata: { help: { command: 'swift test --help', example: { args: ['--filter', suite.name] } } },
                                                      },
                                                  },
                                              ]),
                                    ]),
                              {
                                  verb: 'upgrade',
                                  technology: 'swift',
                                  target: {
                                      executor: executor('upgrade'),
                                      inputs: testInputs,
                                      options: { packages: [folder], requirements },
                                      metadata: { help: { command: 'swift package update --help', example: { options: { dryRun: true } } } },
                                  },
                              },
                          ];
                          const packageClean: CleanPart = {
                              commands: [['swift', 'package', ...located, 'clean']],
                              cwd: '.',
                              cacheCommands: [['swift', 'package', ...located, 'reset']],
                              metadata: {
                                  description: `Removes the build artifacts of ${title}, and under configuration cache its whole build folder, dependency checkouts included`,
                                  help: { command: 'swift package clean --help', example: {} },
                              },
                          };
                          const tidyTargets = (target: DescribedPackage['targets'][number]): readonly TargetPart[] => {
                              const reached = reach([target]);
                              const reachedHeaders = Array.dedupe(reached.flatMap((node) => ('headers' in node ? node.headers : [])));
                              const sources = Array.groupBy(
                                  target.sources.map((source) => join(target.at, source)),
                                  extname,
                              );
                              const headerFiles = UndefinedOr.match(target.headerRoot, { onUndefined: Array.empty<string>, onDefined: (dir) => clangHeadersByRoot.get(systemRootOf(dir)) ?? [] });
                              const [cxxHeaders, cHeaders] = Array.partition(headerFiles, (header) => (CXX_HEADERS.includes(extname(header)) ? Result.succeed(header) : Result.fail(header)));
                              const headerFilter = `--header-filter=(^|/)${RegExp.escape(target.at)}/`;
                              const invocations = [
                                  ...C_FAMILY_SOURCES.map(({ extensions, language, flags }) => ({
                                      files: extensions.flatMap((ext) => sources[ext] ?? []),
                                      filter: language === 'cxx' ? [headerFilter] : [],
                                      flags: [...flags, ...reachedHeaders, ...target.compilerFlags[language]],
                                  })),
                                  { files: cHeaders, filter: [], flags: ['-x', 'c-header', ...reachedHeaders, ...target.compilerFlags.c] },
                                  { files: cxxHeaders, filter: [headerFilter], flags: ['-x', 'c++-header', ...reachedHeaders, ...target.compilerFlags.cxx] },
                              ].filter(({ files }) => files.length > 0);
                              const lint = (...extra: readonly string[]) => ({
                                  sdk: 'macosx',
                                  runs: invocations.map(({ files, filter, flags }) => ['clang-tidy', '--experimental-custom-checks', '--checks=custom-*', '--quiet', ...filter, ...extra, ...files, '--', ...flags, ...macosFlag]),
                              });
                              return invocations.length === 0
                                  ? []
                                  : [
                                        {
                                            verb: 'check',
                                            technology: 'swift',
                                            target: {
                                                executor: runExecutor,
                                                cache: true,
                                                inputs: [
                                                    ...inputs,
                                                    ...reached.flatMap((node) => [...inputsOf(node), ...('at' in node ? (targetManifests.get(node) ?? []) : [])]),
                                                    ...Array.dedupe([target.at, ...Array.fromNullishOr(target.headerRoot).map(systemRootOf)].flatMap(NxWorkspace.ancestorsOrSelf)).map((at) => NxWorkspace.fileset(at, '.clang-tidy')),
                                                    { runtime: 'clang-tidy --version' },
                                                    { runtime: 'xcrun --sdk macosx --show-sdk-build-version' },
                                                    APPLE_CLANG_RUNTIME,
                                                ],
                                                options: lint(),
                                            },
                                        },
                                        { verb: 'fix', technology: 'swift', target: { executor: runExecutor, options: lint('--fix', '--warnings-as-errors=-*') } },
                                    ];
                          };
                          const main = targets.find((target) => target.name === title);
                          const modules = isBenchmarkPackage ? [] : targets.filter((target) => target.type !== 'test' && target.name !== title && ownsNativeCheck(target)).map((target) => ({ name: target.name, root: target.at, target, rows: tidyTargets(target), clean: undefined }));
                          const hosted = (built ? [] : targets).flatMap(({ name: hostedName, at, host }): readonly ProjectPart[] =>
                              UndefinedOr.match(host, {
                                  onUndefined: () => [],
                                  onDefined: (held) => [
                                      {
                                          file,
                                          name: hostedName,
                                          root: at,
                                          technology: 'swift',
                                          hosted: { host: held, runner: root },
                                          targets: [
                                              {
                                                  verb: 'test-host',
                                                  technology: 'swift',
                                                  target: {
                                                      executor: runExecutor,
                                                      cache: false,
                                                      parallelism: false,
                                                      dependsOn: [{ projects: [name], target: buildTarget }],
                                                      inputs: testInputs,
                                                      options: { runs: [['swift', 'test', ...pinned, '--filter', `^${hostedName}\\.`]] },
                                                      metadata: { description: `Runs ${held} host tests of ${hostedName} through ${title}`, help: { command: 'swift test --help', example: { args: ['--verbose'] } } },
                                                  },
                                              },
                                          ],
                                      },
                                  ],
                              }),
                          );
                          const suites = (built ? [] : targets).flatMap((target): readonly ProjectPart[] =>
                              UndefinedOr.match(target.bench, {
                                  onUndefined: () => [],
                                  onDefined: ({ gated, linked }) => {
                                      const committed = NxWorkspace.benchmarkPaths({ root: target.at, name: target.name }, context);
                                      const suiteInputs = [...inputs, ...reach([target]).flatMap(inputsOf), resolvedLock];
                                      const release = (traits: readonly string[]) => {
                                          const traited = SwiftPackage.traited(scratch, traits);
                                          return ['swift', 'build', '--package-path', folder, '--scratch-path', traited.scratch, ...traited.flags, '--force-resolved-versions', '--no-color-diagnostics', '--disable-index-store', '--configuration', 'release', '--product', target.name] as const;
                                      };
                                      const compiled = (verb: 'build' | 'check', traits: readonly string[]): TargetPart => ({
                                          verb,
                                          technology: 'swift',
                                          target: {
                                              executor: runExecutor,
                                              cache: true,
                                              inputs: suiteInputs,
                                              options: { runs: [release(traits)] },
                                              metadata: {
                                                  description: `Builds benchmark target ${target.name} of ${title} in release${Array.match(traits, { onEmpty: () => '', onNonEmpty: (enabled) => ` with traits ${enabled.join(', ')}` })}`,
                                                  help: { command: 'swift build --help', example: { args: ['--jobs', '4'] } },
                                              },
                                          },
                                      });
                                      return [
                                          {
                                              file,
                                              name: target.name,
                                              root: target.at,
                                              technology: 'swift',
                                              bench: { host: linked ?? (links.some(({ from, to }) => from === target && 'at' in to && shaded.has(to.at)) ? METAL_HOST : undefined) },
                                              targets: [
                                                  compiled('build', BenchMode.timed.traits),
                                                  ...(gated ? [compiled('check', BenchMode.counted.traits)] : []),
                                                  {
                                                      verb: 'bench',
                                                      technology: 'swift',
                                                      target: {
                                                          executor: executor('bench'),
                                                          cache: false,
                                                          parallelism: false,
                                                          inputs: suiteInputs,
                                                          options: { packagePath: folder, ...(gated ? { target: target.name } : { mode: 'executable', executable: target.name }), ...(options.outputPath !== undefined && { outputDir: resolveOutput(options.outputPath, target.at, target.name) }), ...committed },
                                                          ...(gated && { configurations: { ...(committed.baselinesDir !== undefined && { update: { updateBaseline: true } }), smoke: { mode: 'smoke' }, stacks: { mode: 'stacks' } } }),
                                                          metadata: {
                                                              description: gated ? `Runs Release benchmark target ${target.name} of ${title} via ordo-one/benchmark, gating it against its committed baseline` : `Runs companion executable ${target.name} of ${title} in release`,
                                                              help: { command: 'swift package benchmark --help', example: { options: { updateBaseline: true } } },
                                                          },
                                                      },
                                                  },
                                              ],
                                          },
                                      ];
                                  },
                              }),
                          );
                          return [
                              ...[{ name, root, target: main, rows: [...packageTargets, ...Array.fromNullishOr(main).filter(ownsNativeCheck).flatMap(tidyTargets)], clean: packageClean }, ...modules].map(({ target, rows, clean, ...part }): ProjectPart => {
                                  const product = target?.product;
                                  const plist = target?.plist;
                                  const entitlements = target?.entitlements ?? [];
                                  const shared = { file, name: part.name, root: part.root, technology: 'swift' as const, clean };
                                  return UndefinedOr.match(product, {
                                      onUndefined: () => ({ ...shared, targets: rows }),
                                      onDefined: (productName) => {
                                          const productInputs = [...buildMembers(local, [productName]).flatMap(inputsOf), resolvedLock];
                                          const signed = { run: [...releaseCmd, '--product', productName], sign: ['codesign', '--force', '--options', 'runtime', ...entitlements.flatMap((at) => ['--entitlements', at])] };
                                          const installRows: readonly TargetPart[] = shipped.includes(productName)
                                              ? []
                                              : [
                                                    {
                                                        verb: 'install',
                                                        technology: 'swift',
                                                        target: {
                                                            executor: executor('install'),
                                                            inputs: productInputs,
                                                            options: { products: [{ ...signed, product: productName, executable: join(releaseProducts, productName) }] },
                                                            metadata: { help: { command: 'swift build --help', example: { args: ['--jobs', '4'] } } },
                                                        },
                                                    },
                                                ];
                                          return UndefinedOr.match(plist, {
                                              onUndefined: () => ({ ...shared, targets: [...rows, ...installRows] }),
                                              onDefined: (plistPath) => {
                                                  const productDir = options.outputPath === undefined ? releaseProducts : join(resolveOutput(options.outputPath, part.root, part.name), 'products', productName);
                                                  const packOutput = NxWorkspace.fileset(join(productDir, `${productName}.zip`));
                                                  const packRow: TargetPart = {
                                                      verb: 'pack',
                                                      release: true,
                                                      technology: 'swift',
                                                      target: {
                                                          executor: executor('pack'),
                                                          cache: true,
                                                          ...(part.root === root && !built && { dependsOn: [buildTarget] }),
                                                          inputs: [NxWorkspace.fileset(plistPath), ...productInputs, { env: 'ASC_API_KEY_ID' }],
                                                          options: { products: [{ ...signed, executable: join(releaseProducts, productName), folder: productDir }], outputs: [packOutput] },
                                                          configurations: { release: { release: true, outputs: [packOutput] } },
                                                          metadata: { help: { command: 'man ditto', example: { args: ['--norsrc'] } } },
                                                      },
                                                  };
                                                  return { ...shared, manifest: relative(part.root, plistPath), targets: [...rows, ...installRows, packRow] };
                                              },
                                          });
                                      },
                                  });
                              }),
                              ...hosted,
                              ...suites,
                          ];
                      }),
                      ...analyzedContainers.flatMap((container): readonly ProjectPart[] => {
                          const { path, schemes, file, root, name, built, located, documents, masters } = container;
                          const resolvedOutput = Option.fromUndefinedOr(options.outputPath).pipe(
                              Option.map((at) => resolveOutput(at, root, name)),
                              Option.getOrUndefined,
                          );
                          const buildTarget = targetName('build');
                          const packTarget = targetName('pack');
                          const upgradeTarget = targetName('upgrade');
                          const isWorkspace = extname(built) === '.xcworkspace';
                          const released = extname(path) === '.xcodeproj';
                          const lock = join(built, isWorkspace ? '' : 'project.xcworkspace', 'xcshareddata', 'swiftpm', 'Package.resolved');
                          const flags = [isWorkspace ? '-workspace' : '-project', built, '-skipMacroValidation', '-skipPackagePluginValidation'] as const;
                          const cloned = relative(workspaceRoot, NxWorkspace.dataDirectory(workspaceRoot, 'xcode-packages', path));
                          const destination = ['-destination', `platform=macOS,arch=${machine()},variant=macos`] as const;
                          const generic = ['-destination', 'generic/platform=macOS'] as const;
                          const invoke = (action: string, scheme: string, ...extra: readonly string[]): Array.NonEmptyReadonlyArray<string> => ['xcodebuild', action, ...flags, '-onlyUsePackageVersionsFromResolvedFile', '-scheme', scheme, ...extra];

                          const scopeOf = (action: keyof AnalyzerScheme['actions'], selected: readonly AnalyzerScheme[] = schemes) => {
                              const entries = selected.flatMap(({ actions }) => actions[action]);
                              const projects = nativeClosure([...entries.map(Struct.get('container')), ...(released ? [path] : [])]);
                              const direct = entries.flatMap(({ container: at, target }) =>
                                  packageAt(at).flatMap((local) => [
                                      local,
                                      ...Array.union(
                                          local.targets.filter((member) => member.name === target),
                                          findProductTargets(local, [target]),
                                      ),
                                  ]),
                              );
                              const linked = projects.flatMap(({ products }) => Record.collect(products, (at, names) => packageAt(at).flatMap((local) => [local, ...findProductTargets(local, names)]))).flat();
                              const packageMembers = reach(Array.dedupe([...direct, ...linked]));
                              return { projects, packageMembers, schemeFiles: selected.map(Struct.get('file')), buildFiles: projects.flatMap(Struct.get('buildFiles')) };
                          };
                          const buildScope = scopeOf('build');
                          const checkScope = scopeOf('analyze');
                          const testScope = scopeOf('test', schemes.filter(Struct.get('tests')));
                          const archiveScope = scopeOf(
                              'archive',
                              schemes.filter(({ archive }) => archive !== undefined),
                          );
                          const packages = Array.dedupe([buildScope, checkScope, testScope, archiveScope].flatMap(Struct.get('packageMembers'))).filter((member): member is DescribedPackage => !('type' in member));
                          const seed = packages.map(({ folder }) => join(folder, 'Package.resolved')).at(0);
                          const configured = Record.fromIterableWith(container.configurations, (configuration) => [configuration, ['-configuration', configuration]] as const);
                          const launches = Array.dedupe(schemes.flatMap(({ launch }) => Array.fromNullishOr(launch)));
                          const launched = Predicate.isTupleOf(launches, 1) ? { defaultConfiguration: launches[0].toLowerCase() } : {};
                          const builds = schemes.map((scheme) => invoke('build', scheme.name, ...destination));
                          const analyzes = schemes.map((scheme) => invoke('analyze', scheme.name, ...destination));
                          const modules = new Set(buildScope.packageMembers.flatMap((member) => ('at' in member ? [member.at] : [])));
                          const ownsMetal = metal.some((group) => group.root !== undefined && modules.has(group.root));
                          const shaders = extname(path) === '.xcworkspace' && ownsMetal ? metal.filter(({ root: moduleRoot, units }) => units.length > 0 && (moduleRoot === undefined || modules.has(moduleRoot))) : [];
                          const runner = relativize(Metal.file);
                          const triggers = ['nx.json', ...packages.map(({ file: manifest }) => manifest)];
                          const shaderInputs = (group: (typeof shaders)[number], config: string) => [
                              ...[config, ...triggers, runner, ...group.units].filter(NxWorkspace.isWorkspacePath).map((entry) => NxWorkspace.fileset(entry)),
                              ...group.headers.filter(NxWorkspace.isWorkspacePath).map((pattern) => posix.join('{workspaceRoot}', pattern)),
                          ];
                          const shaderAnalyses = Array.fromNullishOr(options.metalConfig).flatMap((config) =>
                              shaders.map((group) => {
                                  const { units, includes, headers } = group;
                                  return {
                                      cacheable: Metal.cacheable(workspaceRoot, { config, group, environment }),
                                      inputs: shaderInputs(group, config),
                                      command: ['node', runner, `--config=${config}`, ...triggers.map((at) => `--trigger=${at}`), ...includes.map((at) => `--include=${at}`), ...headers.map((pattern) => `--header=${pattern}`), '--', ...units],
                                  };
                              }),
                          );
                          const shaderAnalysis = Array.match(shaderAnalyses, {
                              onEmpty: () => [],
                              onNonEmpty: (analyses) => [
                                  {
                                      name: targetName('analyze'),
                                      technology: 'metal',
                                      target: {
                                          executor: `${NxWorkspace.library.name}:run`,
                                          cache: analyses.every(Struct.get('cacheable')),
                                          inputs: Array.dedupe([Metal.version, Metal.scope, ...Metal.environment, ...analyses.flatMap(Struct.get('inputs'))]),
                                          options: { commands: analyses.map(Struct.get('command')), parallel: true },
                                          metadata: { description: `Runs the Metal static analyzer over the shaders of every shader module ${name} builds` },
                                      },
                                  },
                              ],
                          });
                          const archives = schemes.flatMap(({ name: scheme, archive, launch }) => Array.fromNullishOr(archive).map((held) => ({ scheme, launch, ...held })));
                          const archived = Array.cartesianWith(Array.fromNullishOr(resolvedOutput), archives, (at, { scheme, configuration, feed }) => {
                              const archive = join(at, 'archives', scheme, `${scheme}.xcarchive`);
                              const packageDir = join(at, 'packages', scheme);
                              return {
                                  feed,
                                  archive,
                                  packageDir,
                                  archiveOutput: NxWorkspace.fileset(archive),
                                  zipOutput: NxWorkspace.fileset(packageDir, '*.zip'),
                                  dmgOutput: NxWorkspace.fileset(packageDir, '*.dmg'),
                                  archiveRun: invoke('archive', scheme, ...generic, '-archivePath', archive, '-configuration', configuration),
                                  devArchiveRun: invoke('archive', scheme, ...generic, '-configuration', configuration),
                              };
                          });
                          const debugged = Array.groupBy(
                              archives.flatMap(({ scheme, launch }) => Array.fromNullishOr(launch).map((configuration) => ({ configuration, run: invoke('build', scheme, ...destination, '-configuration', configuration) }))),
                              ({ configuration }) => configuration.toLowerCase(),
                          );
                          const tests = schemes
                              .filter(Struct.get('tests'))
                              .flatMap(({ name: scheme, plans }) => Array.match(plans, { onEmpty: () => [{ default: true, scheme, plan: Array.empty<string>() }], onNonEmpty: Array.map((plan) => ({ default: plan.default, scheme, plan: [plan.name] })) }))
                              .map((row) => ({ ...row, bundle: [row.scheme, ...row.plan], run: invoke('test', row.scheme, ...destination, ...row.plan.flatMap((plan) => ['-testPlan', plan])) }));
                          const [defaults, others] = Array.partition(tests, (row) => (row.default ? Result.succeed(row) : Result.fail(row)));
                          const plans = Array.groupBy(others, ({ plan }) => plan.join('').toLowerCase());
                          const configureTests = (rows: readonly { readonly run: Array.NonEmptyReadonlyArray<string>; readonly bundle: readonly string[] }[], added: readonly string[] = [], ...variant: readonly string[]) => ({
                              runs: rows.map((row) => [...row.run, ...added]),
                              ...(resolvedOutput !== undefined && { results: rows.map(({ bundle }) => join(resolvedOutput, 'results', `${[...bundle, ...variant].join('-')}.xcresult`)) }),
                          });

                          const basePaths = [file, marker(built), ...container.inputs, lock, ...Array.fromNullishOr(seed)];
                          const buildFiles = Array.dedupe([buildScope, checkScope, testScope, archiveScope].flatMap(Struct.get('buildFiles'))).filter(NxWorkspace.isContained);
                          const actionInputs = (action: 'build' | 'archive' | 'test' | 'analyze', scopes: readonly ReturnType<typeof scopeOf>[]) => {
                              const projects = Array.dedupe(scopes.flatMap(Struct.get('projects')));
                              const folders = Array.dedupe(projects.map(Struct.get('root')));
                              const files = [...basePaths, ...scopes.flatMap(Struct.get('schemeFiles')), ...projects.flatMap((project) => [project.file, ...project.inputs])];
                              const outputs = Array.dedupe(scopes.flatMap(Struct.get('buildFiles'))).filter(NxWorkspace.isContained);
                              return [
                                  ...folders.flatMap((folder) => [NxWorkspace.fileset(folder, '**/*'), ...(action === 'test' ? [] : [`!${NxWorkspace.fileset(folder, '**/*.xctestplan')}`])]),
                                  ...files.filter((at) => NxWorkspace.isContained(at) && (action === 'test' || extname(at) !== '.xctestplan')).map((at) => NxWorkspace.fileset(at)),
                                  ...scopes.flatMap(Struct.get('packageMembers')).flatMap(inputsOf),
                                  ...outputs.flatMap((at) => [escapeGlob(at), join(escapeGlob(at), '**/*')]).flatMap((output) => [join('{workspaceRoot}', output), { dependentTasksOutputFiles: output }]),
                                  { runtime: 'xcodebuild -version' },
                                  { env: 'XCODE_XCCONFIG_FILE' },
                              ];
                          };
                          const buildInputs = actionInputs('build', archived.length > 0 ? [buildScope, archiveScope] : [buildScope]);
                          const checkInputs = actionInputs('analyze', [checkScope]);
                          const testInputs = actionInputs('test', [testScope]);
                          const packInputs = actionInputs('archive', [archiveScope]);

                          const syncGenerators = schemes.some((scheme) => scheme.containers.every(isPackagePath)) ? [executor('package-schemes')] : undefined;
                          const ranBase = { executor: executor('run'), cache: xcodeCacheable, parallelism: false, ...(syncGenerators !== undefined && { syncGenerators }) };
                          const buildConfigurations: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, unknown>> = {
                              ...Record.mapEntries(configured, (added, variant) => [variant.toLowerCase(), { runs: builds.map((argv) => [...argv, ...added]) }]),
                              ...(archived.length > 0 && { release: { runs: archived.map(Struct.get('archiveRun')), outputs: archived.map(Struct.get('archiveOutput')) } }),
                          };
                          const maxTestResults = Math.max(defaults.length, ...Record.values(plans).map((rows) => rows.length));
                          const otherPackageNames = Array.dedupe(packages.map(Struct.get('name'))).filter((packageName) => packageName !== name);
                          const feeds = Array.dedupe(archived.flatMap(({ feed }) => Array.fromNullishOr(feed)));
                          const codegen = masters.map((folder) => ({
                              name: targetName('codegen'),
                              technology: 'xcode' as const,
                              target: {
                                  executor: executor('codegen'),
                                  cache: true,
                                  inputs: [NxWorkspace.fileset(folder, '**/*')],
                                  outputs: documents.map((document) => NxWorkspace.fileset(document)),
                                  options: { documents },
                                  metadata: { description: 'Writes each Icon Composer document the project builds from the mark master in its icons folder' },
                              },
                          }));
                          const generating = codegen.map(Struct.get('name'));
                          const compiling = [...(released ? [`^${buildTarget}`] : []), ...generating];
                          const checking = [...compiling, ...shaderAnalysis.map(Struct.get('name'))];

                          const targets: TargetPart[] = [
                              ...codegen,
                              ...shaderAnalysis,
                              ...(schemes.length > 0
                                  ? [
                                        {
                                            verb: 'build',
                                            technology: 'xcode' as const,
                                            target: {
                                                ...ranBase,
                                                inputs: buildInputs,
                                                ...(archived.length === 0 && { outputs: [] }),
                                                ...(Array.isReadonlyArrayNonEmpty(compiling) && { dependsOn: compiling }),
                                                options: { runs: builds },
                                                configurations: buildConfigurations,
                                                ...launched,
                                                metadata: { description: 'Builds each shared scheme for the architecture of this Mac only, archiving under configuration release', help: { command: 'xcodebuild build -help', example: { args: ['-quiet'] } } },
                                            },
                                        },
                                        {
                                            verb: 'check',
                                            technology: 'xcode' as const,
                                            target: {
                                                ...ranBase,
                                                inputs: [...checkInputs, ...Array.fromNullishOr(options.metalConfig).flatMap((config) => shaders.flatMap((group) => shaderInputs(group, config)))],
                                                ...(Array.isReadonlyArrayNonEmpty(checking) && { dependsOn: checking }),
                                                options: { runs: analyzes },
                                                configurations: Record.mapEntries(configured, (added, variant) => [variant.toLowerCase(), { runs: analyzes.map((argv) => [...argv, ...added]) }]),
                                                ...launched,
                                                metadata: { description: 'Builds and analyzes each shared scheme for the architecture of this Mac only', help: { command: 'xcodebuild analyze -help', example: { args: ['-quiet'] } } },
                                            },
                                        },
                                        {
                                            verb: 'upgrade',
                                            technology: 'xcode' as const,
                                            target: {
                                                executor: executor('upgrade'),
                                                parallelism: false,
                                                inputs: buildInputs,
                                                ...(otherPackageNames.length > 0 && { dependsOn: [{ projects: otherPackageNames, target: upgradeTarget, params: 'forward' as const }] }),
                                                options: {
                                                    containers: schemes.slice(0, 1).map(({ name: scheme }) => ({
                                                        lock,
                                                        cloned,
                                                        ...(seed !== undefined && { seed }),
                                                        resolve: ['xcodebuild', '-resolvePackageDependencies', ...flags, '-clonedSourcePackagesDirPath', cloned, '-scheme', scheme],
                                                    })),
                                                },
                                                metadata: {
                                                    description: seed === undefined ? `Moves Package.resolved of ${name} to the newest releases its requirements allow` : `Links Package.resolved of ${name} to ${seed}, then resolves its packages`,
                                                    help: { command: 'xcodebuild -resolvePackageDependencies -help', example: { options: { dryRun: true } } },
                                                },
                                            },
                                        },
                                    ]
                                  : []),
                              ...(tests.length > 0
                                  ? [
                                        {
                                            verb: 'test',
                                            technology: 'xcode' as const,
                                            target: {
                                                ...ranBase,
                                                inputs: testInputs,
                                                ...(Array.isReadonlyArrayNonEmpty(compiling) && { dependsOn: compiling }),
                                                options: configureTests(defaults),
                                                ...(resolvedOutput !== undefined && maxTestResults > 0 && { outputs: Array.makeBy(maxTestResults, (index) => `{options.results.${index}}`) }),
                                                configurations: { ...Record.mapEntries({ ...configured, ...SANITIZERS }, (added, variant) => [variant.toLowerCase(), configureTests(defaults, added, variant)]), ...Record.map(plans, (rows) => configureTests(rows)) },
                                                ...launched,
                                                metadata: { description: 'Tests the default test plan of each shared scheme, or a non-default plan under the configuration of its lowercase name', help: { command: 'xcodebuild test -help', example: { args: ['-only-testing:<Target>/<Suite>/<test>()'] } } },
                                            },
                                        },
                                    ]
                                  : []),
                              ...(archives.length > 0
                                  ? [
                                        {
                                            verb: 'install',
                                            technology: 'xcode' as const,
                                            target: {
                                                executor: executor('install'),
                                                parallelism: false,
                                                dependsOn: [`^${buildTarget}`, ...generating],
                                                inputs: buildInputs,
                                                options: { runs: archives.map(({ scheme, configuration }) => invoke('archive', scheme, ...generic, '-configuration', configuration)), ...(resolvedOutput !== undefined && { symbols: join(resolvedOutput, 'dSYMs') }) },
                                                configurations: Record.map(debugged, (rows) => ({ runs: rows.map(Struct.get('run')) })),
                                                metadata: { help: { command: 'xcodebuild archive -help', example: { args: ['-jobs', '4'] } } },
                                            },
                                        },
                                    ]
                                  : []),
                              ...(archived.length > 0
                                  ? [
                                        {
                                            verb: 'pack',
                                            release: true,
                                            technology: 'xcode' as const,
                                            target: {
                                                executor: executor('pack'),
                                                cache: xcodeCacheable,
                                                parallelism: false,
                                                dependsOn: [buildTarget, `^${buildTarget}`],
                                                inputs: [...packInputs, { dependentTasksOutputFiles: '**/*' }, ...Array.fromNullishOr(options.exportOptions).map((at) => NxWorkspace.fileset(at)), { env: 'ASC_API_KEY_ID' }],
                                                options: { exports: archived.map(({ devArchiveRun, packageDir }) => ({ run: devArchiveRun, outputDir: packageDir })), outputs: archived.map(Struct.get('zipOutput')), ...(options.exportOptions !== undefined && { exportOptions: options.exportOptions }) },
                                                configurations: { release: { release: true, exports: archived.map(({ archive, packageDir }) => ({ archive, outputDir: packageDir })), outputs: archived.map(Struct.get('dmgOutput')) } },
                                                metadata: { help: { command: 'man ditto', example: { args: ['--norsrc'] } } },
                                            },
                                        },
                                    ]
                                  : []),
                              ...(released && Array.isReadonlyArrayNonEmpty(feeds)
                                  ? [
                                        publish({
                                            technology: 'xcode',
                                            dependsOn: [packTarget],
                                            files: ['**/[!.]*.dmg'],
                                            options: {
                                                env: { RCLONE_S3_PROVIDER: 'Cloudflare' },
                                                credentials: [...SPARKLE_CREDENTIALS],
                                                commands: Array.flatMap(feeds, (raw) => {
                                                    const url = new URL(raw);
                                                    const prefix = posix.dirname(url.pathname).replace(/^\/+/u, '');
                                                    const filename = posix.basename(url.pathname);
                                                    const remote = prefix === '' ? '":s3:${SPARKLE_FEED_BUCKET}"' : `":s3:\${SPARKLE_FEED_BUCKET}/"${quoteShellArg(prefix)}`;
                                                    const outputFlag = filename === 'appcast.xml' ? '' : ` -o {args.scratch}/${quoteShellArg(filename)}`;
                                                    return Array.make(
                                                        `rclone sync ${remote} {args.scratch}`,
                                                        'dest=$(basename {args.file} .dmg) && cp {args.file} {args.scratch}/"${dest}-"{args.version}.dmg',
                                                        `printenv SPARKLE_ED_PRIVATE_KEY | generate_appcast --ed-key-file - --download-url-prefix ${quoteShellArg(new URL('.', url).href)} --auto-prune-update-files${outputFlag} {args.scratch}`,
                                                        `rclone sync {args.scratch} ${remote}`,
                                                    );
                                                }),
                                            },
                                            help: 'generate_appcast --help',
                                        }),
                                    ]
                                  : []),
                          ];

                          const derivedDescription = located === undefined ? '' : `the DerivedData folder of ${name} and `;
                          const clean: CleanPart | undefined =
                              schemes.length > 0
                                  ? {
                                        parallelism: false,
                                        cwd: '.',
                                        commands: schemes.map(({ name: scheme }) => invoke('clean', scheme)),
                                        cacheCommands: Array.fromNullishOr(located).map((scheme) => [
                                            'sh',
                                            '-c',
                                            'set -eo pipefail; root=$("$@" | plutil -extract 0.buildSettings.BUILD_ROOT raw -); [ -n "$root" ] && rm -rf "$(dirname "$(dirname "$root")")"',
                                            'sh',
                                            ...invoke('-showBuildSettings', scheme, ...generic, '-json'),
                                        ]),
                                        cachePatterns: [Glob.escape(cloned)],
                                        metadata: {
                                            description: `Removes the build products of each shared scheme, and under configuration cache ${derivedDescription}the package folder upgrade resolves into`,
                                            help: { command: 'xcodebuild clean -help', example: { args: ['-quiet'] } },
                                        },
                                    }
                                  : undefined;

                          const hostedSuites = defaults.length === 0 ? [] : testScope.packageMembers.flatMap((member) => ('type' in member && member.host !== undefined ? [{ ...member, host: member.host }] : []));
                          const compiled = [...generating, ...(released ? [buildTarget] : [])];
                          const hostedOutputs = resolvedOutput !== undefined && defaults.length > 0 && { outputs: Array.makeBy(defaults.length, (index) => `{options.results.${index}}`) };
                          return [
                              { file, root, name, technology: 'xcode', manifest: released && archived.length > 0 ? relative(root, file) : undefined, feed: feeds[0], buildFiles, targets, clean },
                              ...hostedSuites.map(({ name: suite, at, host }): ProjectPart => ({
                                  file,
                                  root: at,
                                  name: suite,
                                  technology: 'xcode',
                                  hosted: { host, runner: root },
                                  targets: [
                                      {
                                          verb: 'test-host',
                                          technology: 'xcode',
                                          target: {
                                              ...ranBase,
                                              cache: false,
                                              inputs: testInputs,
                                              ...(Array.isReadonlyArrayNonEmpty(compiled) && { dependsOn: compiled.map((target) => ({ projects: [name], target })) }),
                                              options: configureTests(defaults, [`-only-testing:${suite}`], suite),
                                              ...hostedOutputs,
                                              metadata: { description: `Runs ${host} host tests of ${suite} through the default test plan of each shared scheme of ${name}`, help: { command: 'xcodebuild test -help', example: { args: ['-quiet'] } } },
                                          },
                                      },
                                  ],
                              })),
                          ];
                      }),
                  ];
                  const [validGroups, conflictGroups] = Array.partition(Record.toEntries(Array.groupBy(allParts, Struct.get('root'))), (entry) => (entry[1].every(({ name }) => name === entry[1][0].name) ? Result.succeed(entry) : Result.fail(entry)));
                  const failures = new Map<string, Error>([
                      ...legacy.map((file) => [file, new Cause.UnknownError(file, `${file}: no project.xcproj beside it`)] as const),
                      ...(required ? unavailable : []).map(([file, reason]) => [file, new Cause.UnknownError(file, reason)] as const),
                      ...xcodeFailures,
                      ...packageFailures,
                      ...conflictGroups.map(([root, group]) => [group[0].file, new Cause.UnknownError(root, `${root} holds projects named ${group.map(Struct.get('name')).join(' and ')}`)] as const),
                  ]);
                  const listed = Array.dedupe([...describedPackages.flatMap(({ targets }) => targets.flatMap(Struct.get('resources'))), ...analyzedContainers.flatMap(Struct.get('masters'))]).flatMap((at) => [escapeGlob(at), join(escapeGlob(at), '**/*')]);
                  const symlinks = yield* Effect.filterMapEffect(
                      (yield* listed.length > 0 ? glob(listed) : Effect.succeed(Array.empty<readonly string[]>())).flat(),
                      (entry) =>
                          Effect.all([fs.realPath(join(workspaceRoot, entry)), fs.stat(join(workspaceRoot, entry))]).pipe(
                              Effect.map(([real, { type }]) => {
                                  const at = relativize(real);
                                  return at === entry || !NxWorkspace.isWorkspacePath(at) ? Result.failVoid : Result.succeed({ entry, fileset: type === 'Directory' ? NxWorkspace.fileset(at, '**/*') : NxWorkspace.fileset(at) });
                              }),
                              Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Result.failVoid)),
                          ),
                      { concurrency: 'unbounded' },
                  );
                  const metalListings = metal.flatMap(({ headers }) => headers).filter(NxWorkspace.isWorkspacePath);
                  const linked = { sources: Array.dedupe(symlinks.map(({ entry }) => escapeGlob(entry))), listings: Array.dedupe([...listed, ...shaderPatterns, ...metalListings, ...cmakeMarkers, ...clangHeaderGlobs]) };
                  const matched = new Map<string, readonly (typeof symlinks)[number][]>();
                  const assembled = validGroups.map(([root, group]) => {
                      const owner = group.find(({ technology }) => technology === 'xcode') ?? group[0];
                      const manifest = owner.manifest ?? group.flatMap((part) => Array.fromNullishOr(part.manifest))[0];
                      const feed = owner.feed ?? group.flatMap((part) => Array.fromNullishOr(part.feed))[0];
                      const cleanParts = group.flatMap((part) => Array.fromNullishOr(part.clean));
                      const buildFiles = Array.dedupe(group.flatMap(({ buildFiles: held = [] }) => held));
                      const inputs = Record.map(
                          Array.groupBy(
                              group.flatMap(Struct.get('targets')).filter((row) => row.verb !== undefined),
                              Struct.get('verb'),
                          ),
                          (rows) => {
                              const stated = rows.flatMap(({ target }) => target.inputs ?? []);
                              const held = new Set(
                                  stated
                                      .filter(Predicate.isString)
                                      .filter((input) => !input.startsWith('!'))
                                      .flatMap(NxWorkspace.ancestorsOrSelf),
                              );
                              return rows.some(({ target }) => target.inputs !== undefined) ? [...Array.dedupe(stated.filter((input) => !(Predicate.isString(input) && input.startsWith('!') && held.has(input.slice(1).replace(/\/\*\*\/\*$/u, ''))))), ...APPLE_TOOLCHAIN] : undefined;
                          },
                      );
                      return {
                          owner,
                          project: {
                              name: owner.name,
                              metadata: { technologies: Array.dedupe(group.map(Struct.get('technology'))), platforms: ['darwin'], ...(buildFiles.length > 0 && { buildFiles }), ...UndefinedOr.match(owner.hosted?.host ?? owner.bench?.host, { onUndefined: Record.empty, onDefined: (host) => ({ host }) }) },
                              ...(owner.bench !== undefined && { tags: [owner.bench.host === undefined ? 'bench:headless' : 'bench:host'] }),
                              ...(manifest !== undefined && { release: { version: { versionActionsOptions: { manifest, ...(feed !== undefined && { feed }) } } } }),
                              targets: group.flatMap(({ targets }) =>
                                  targets.map((row) => {
                                      const target = UndefinedOr.match(
                                          UndefinedOr.map(row.verb, (verb) => inputs[verb]),
                                          { onUndefined: () => row.target, onDefined: (joined) => ({ ...row.target, inputs: joined }) },
                                      );
                                      const stated = (target.inputs ?? []).filter(Predicate.isString);
                                      const read = (negated: boolean) =>
                                          new Set(
                                              stated
                                                  .filter((input) => input.startsWith('!') === negated)
                                                  .map((input) => posix.relative('{workspaceRoot}', input.replace(/^!/u, '').replace('{projectRoot}', NxWorkspace.fileset(root))))
                                                  .filter(NxWorkspace.isContained)
                                                  .flatMap((pattern) =>
                                                      matched.getOrInsertComputed(pattern, () => {
                                                          const covering = Glob.make(pattern, { dot: true });
                                                          return symlinks.filter(({ entry }) => Glob.match(covering, entry));
                                                      }),
                                                  ),
                                          );
                                      const added = read(false).difference(read(true));
                                      return { ...row, target: added.size === 0 ? target : { ...target, inputs: Array.dedupe([...(target.inputs ?? []), ...added.values().map(Struct.get('fileset'))]) } };
                                  }),
                              ),
                              ...(Array.isReadonlyArrayNonEmpty(cleanParts) && {
                                  clean: {
                                      cwd: '.',
                                      ...(cleanParts.some((item) => (item.commands?.length ?? 0) > 0) && { commands: cleanParts.flatMap(({ commands = [] }) => commands) }),
                                      ...(cleanParts.some((item) => (item.cacheCommands?.length ?? 0) > 0) && { cacheCommands: cleanParts.flatMap(({ cacheCommands = [] }) => cacheCommands) }),
                                      ...(cleanParts.some((item) => (item.cachePatterns?.length ?? 0) > 0) && { cachePatterns: Array.dedupe(cleanParts.flatMap(({ cachePatterns = [] }) => cachePatterns)) }),
                                      ...(cleanParts.some((item) => item.parallelism === false) && { parallelism: false }),
                                      ...(cleanParts.at(-1)?.metadata !== undefined && { metadata: cleanParts.at(-1)?.metadata }),
                                  },
                              }),
                          },
                          root,
                      };
                  });
                  const projectsByOwnerFile = new Map(Record.toEntries(Array.groupBy(assembled, ({ owner }) => owner.file)).map(([ownerFile, held]) => [ownerFile, Record.fromIterableWith(held, ({ root, project }) => [root, project] as const)] as const));
                  const hostedEdges = (file: string) => allParts.flatMap(({ file: owner, root, hosted }): readonly RawProjectGraphDependency[] => (owner === file && hosted !== undefined ? [{ source: root, target: hosted.runner, type: DependencyType.implicit }] : []));
                  const containerEdgesByFile = new Map(
                      analyzedContainers.map(
                          ({ file, root, projects, products }) =>
                              [
                                  file,
                                  Array.dedupeWith(
                                      [
                                          ...hostedEdges(file),
                                          ...projects
                                              .flatMap((at) => packageAt(at).map((local) => [local, products[at]] as const))
                                              .filter(([local]) => local.root !== root)
                                              .flatMap(([local, named]) => linkedTargets(local, named))
                                              .map(rootOf)
                                              .filter((target) => target !== root)
                                              .map((target): RawProjectGraphDependency => ({ source: root, target, type: DependencyType.implicit })),
                                      ],
                                      (left, right) => left.source === right.source && left.target === right.target,
                                  ),
                              ] as const,
                      ),
                  );
                  const containerEntryFor = (file: string) => {
                      const container = analyzedContainers.find((entry) => entry.file === file);
                      const referred = container?.schemes.flatMap(({ actions }) => Record.values(actions).flatMap((buildables) => buildables.map(Struct.get('container')))) ?? [];
                      const packages = packageClosure([...referred, ...(container?.projects ?? []), ...nativeClosure(referred).flatMap(Struct.get('projects'))].flatMap(packageAt));
                      return analyzerMissing
                          ? { warnings: warningsFor(file) }
                          : {
                                projects: projectsByOwnerFile.get(file) ?? {},
                                edges: containerEdgesByFile.get(file) ?? [],
                                sources:
                                    hasNativeAliases || !xcodeCacheable
                                        ? []
                                        : Array.dedupe([XCODE_GLOB, XCODE_AUX_GLOB, ...analyzer.sources, ...packages.flatMap(({ folder, file: manifest, packageManifest }) => [escapeGlob(manifest), join(escapeGlob(folder), 'Package@swift-*.swift'), ...packageManifest.map(escapeGlob)]), ...linked.sources]),
                                listings: Array.dedupe([...linked.listings, ...packages.flatMap(({ file: manifest }) => packageListings.get(manifest) ?? [])]),
                                installed: [...analyzer.installed, ...reader.installed],
                                environment: GRAPH_ENVIRONMENT,
                                warnings: warningsFor(file),
                            };
                  };
                  return (file: string) =>
                      UndefinedOr.match(failures.get(file), {
                          onDefined: Effect.fail,
                          onUndefined: () =>
                              Match.value(basename(file)).pipe(
                                  Match.when('Package.swift', () =>
                                      Array.match(reader.installed, {
                                          onEmpty: () => ({ warnings: warningsFor(file) }),
                                          onNonEmpty: (installed) => ({
                                              projects: projectsByOwnerFile.get(file) ?? {},
                                              edges: [...(edgesByFile.get(file) ?? []), ...hostedEdges(file)],
                                              sources: hasNativeAliases
                                                  ? []
                                                  : Array.dedupe([
                                                        escapeGlob(file),
                                                        join(escapeGlob(dirname(file)), 'Package@swift-*.swift'),
                                                        join(escapeGlob(dirname(file)), '**', 'Package.swift'),
                                                        join(escapeGlob(dirname(file)), '**', '{Info.plist,*.entitlements}'),
                                                        XCODE_GLOB,
                                                        '**/*.xcscheme',
                                                        ...packageClosure(packageAt(dirname(file))).flatMap(({ folder, file: depFile, packageManifest }) => [escapeGlob(depFile), join(escapeGlob(folder), 'Package@swift-*.swift'), ...packageManifest.map(escapeGlob)]),
                                                        ...linked.sources,
                                                    ]),
                                              listings: Array.dedupe([...linked.listings, ...packageClosure(packageAt(dirname(file))).flatMap(({ file: manifest }) => packageListings.get(manifest) ?? [])]),
                                              installed: [...installed, ...analyzer.installed],
                                              environment: GRAPH_ENVIRONMENT,
                                              warnings: warningsFor(file),
                                          }),
                                      }),
                                  ),
                                  Match.when('project.pbxproj', () => ({ sources: [escapeGlob(file), escapeGlob(join(dirname(file), 'project.xcproj'))] })),
                                  Match.when('contents.xcworkspacedata', () => (isPackagePath(dirname(dirname(file))) ? containerEntryFor(file) : { sources: [escapeGlob(file)] })),
                                  Match.orElse(() => containerEntryFor(file)),
                              ),
                      });
              })
            : (file: string) => ({ sources: [escapeGlob(file)] }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
