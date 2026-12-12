import { findPackageJSON } from 'node:module';
import { basename, dirname, extname, isAbsolute, join, posix, relative, resolve } from 'node:path';
import { platform } from 'node:process';
import { pathToFileURL } from 'node:url';
import { DependencyType, escapeGlob, normalizePath, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { getDaemonClientEnvGeneration, hashFile, hashObject, PluginCache, quoteShellArg } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { paths } from '@rasm/nx/workspace/paths';
import { Array, Cause, Config, Effect, FileSystem, Function, Glob, Graph, Match, Option, Order, Predicate, Record, Ref, Result, Schema, SemVer, Struct, UndefinedOr } from 'effect';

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
    readonly manifest: string | undefined;
    readonly feed: string | undefined;
    readonly buildFiles: readonly string[];
    readonly targets: readonly TargetPart[];
    readonly clean: CleanPart | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const XCODE_GLOB = '**/{*.xcodeproj/project.xcproj,*.xcodeproj/project.pbxproj,*.xcworkspace/contents.xcworkspacedata}';
const XCODE_AUX_GLOB = '**/*.{xcscheme,xcconfig,xctestplan,entitlements,plist}';
const SWIFT_RUNTIME = { runtime: 'swift -print-target-info | plutil -extract compilerVersion raw - && xcrun --show-sdk-build-version && uname -sm' } as const;
const SANITIZERS = { asan: ['-enableAddressSanitizer', 'YES', '-enableUndefinedBehaviorSanitizer', 'YES'], tsan: ['-enableThreadSanitizer', 'YES'] } as const;
const SPARKLE_CREDENTIALS = ['SPARKLE_ED_PRIVATE_KEY', 'SPARKLE_FEED_BUCKET', 'RCLONE_S3_ENDPOINT', 'RCLONE_S3_ACCESS_KEY_ID', 'RCLONE_S3_SECRET_ACCESS_KEY'] as const;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        ...Struct.Record(['outputPath', 'exportOptions', 'metalConfig', 'swiftlintConfig'], Schema.optionalKey(Schema.NonEmptyString)),
        ...Struct.Record(['metalIncludes', 'metalHeaders', 'metalSources'], Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey)),
    }),
) {}

const Strings = Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));
const PackageFiles = Schema.fromJsonString(Schema.Struct({ files: Strings }));
const Payload = <S extends Schema.Top>(value: S) => Schema.optionalKey(Schema.Struct({ value }).pipe(Schema.encodeKeys({ value: '_0' })));
const Setting = Schema.Struct({
    tool: Schema.String,
    condition: Schema.optionalKey(Schema.Struct({ config: Schema.optionalKey(Schema.String), platformNames: Strings })),
    kind: Schema.Struct({ define: Payload(Schema.String), headerSearchPath: Payload(Schema.String), unsafeFlags: Payload(Strings) }),
});

class SwiftPackage extends Schema.Opaque<SwiftPackage>()(
    Schema.Struct({
        described: Schema.Struct({
            name: Schema.String,
            platforms: Schema.Array(Schema.Struct({ name: Schema.String, version: Schema.String })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
            dependencies: Schema.Array(
                Schema.Struct({
                    url: Schema.optionalKey(Schema.String),
                    requirement: Schema.optionalKey(Schema.Struct({ range: Schema.Struct({ lower_bound: Schema.SemVerFromString, upper_bound: Schema.SemVerFromString }).pipe(Schema.Array, Schema.optionalKey) })),
                }),
            ),
            targets: Schema.Array(
                Schema.Struct({
                    name: Schema.String,
                    type: Schema.String,
                    module_type: Schema.String,
                    path: Schema.String,
                    sources: Strings,
                    target_dependencies: Strings,
                    product_dependencies: Strings,
                    resources: Schema.Array(Schema.Struct({ path: Schema.String })).pipe(Schema.optionalKey),
                }),
            ),
            products: Schema.Array(Schema.Struct({ name: Schema.String, targets: Schema.Array(Schema.String), type: Schema.Record(Schema.String, Schema.Unknown) })),
        }).pipe(Schema.fromJsonString),
        dumped: Schema.Struct({
            dependencies: Schema.Array(
                Schema.Struct({
                    fileSystem: Schema.Struct({ identity: Schema.String, path: Schema.String, nameForTargetDependencyResolutionOnly: Schema.optionalKey(Schema.String) }).pipe(Schema.Array, Schema.optionalKey),
                }),
            ),
            targets: Schema.Array(
                Schema.Struct({
                    name: Schema.String,
                    exclude: Strings,
                    publicHeadersPath: Schema.optionalKey(Schema.String),
                    settings: Schema.Array(Setting),
                    dependencies: Schema.Array(Schema.Struct({ product: Schema.optionalKey(Schema.TupleWithRest(Schema.Tuple([Schema.String, Schema.NullOr(Schema.String)]), [Schema.Unknown])) })),
                    pluginUsages: Schema.Struct({
                        plugin: Schema.optionalKey(Schema.TupleWithRest(Schema.Tuple([Schema.String, Schema.NullOr(Schema.String)]), [Schema.Unknown])),
                    }).pipe(Schema.Array, Schema.NullOr, Schema.withDecodingDefaultKey(Effect.succeed(null))),
                }),
            ),
        }).pipe(Schema.fromJsonString),
        debug: Schema.String,
        release: Schema.String,
    }),
) {}

const Stamp = Schema.fromJsonString(Schema.Struct({ sources: Schema.Array(Schema.String), files: Schema.Record(Schema.String, Schema.String) }));

class AnalyzerScheme extends Schema.Opaque<AnalyzerScheme>()(
    Schema.Struct({
        name: Schema.String,
        containers: Schema.Array(Schema.String),
        plans: Schema.Array(Schema.Struct({ name: Schema.String, default: Schema.Boolean })),
        tests: Schema.Boolean,
        launch: Schema.optionalKey(Schema.String),
        archive: Schema.optionalKey(Schema.Struct({ configuration: Schema.String, feed: Schema.optionalKey(Schema.String) })),
    }),
) {}

class AnalyzerContainerRaw extends Schema.Opaque<AnalyzerContainerRaw>()(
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
        containers: Schema.Array(AnalyzerContainerRaw),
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

const metalInputs = (options: Options) => [...Array.fromNullishOr(options.metalConfig).map((at) => paths.fileset(at)), ...(options.metalSources ?? []).map((pattern) => posix.join('{workspaceRoot}', pattern)), ...(options.metalHeaders ?? []).map((pattern) => posix.join('{workspaceRoot}', pattern))];

const maxMacosVersion = (platforms: readonly { readonly name: string; readonly version: string }[]) =>
    Array.match(platforms.filter(({ name }) => name.toLowerCase() === 'macos').map(Struct.get('version')), {
        onEmpty: Function.constUndefined,
        onNonEmpty: Array.max((left, right) => Order.Number(left.localeCompare(right, undefined, { numeric: true }), 0)),
    });

const usesBenchmarkPlugin = (pluginUsages: SwiftPackage['dumped']['targets'][number]['pluginUsages']) => (pluginUsages ?? []).some(({ plugin }) => plugin?.[0] === 'BenchmarkPlugin');

const describePackage = ({
    file,
    decoded: { described, dumped, ...bins },
    files,
    bundled,
    builder,
    options,
    relativize,
}: {
    readonly file: string;
    readonly decoded: SwiftPackage;
    readonly files: readonly string[];
    readonly bundled: readonly string[];
    readonly builder: { readonly name: string; readonly root: string } | undefined;
    readonly options: Options;
    readonly relativize: (at: string) => string;
}) => {
    const folder = dirname(file);
    const { name, root } = builder ?? { name: described.name, root: folder };
    const stated = new Map(dumped.targets.map((target) => [target.name, target] as const));
    const isBenchmarkPackage = dumped.targets.some(({ pluginUsages }) => usesBenchmarkPlugin(pluginUsages));
    const targets = described.targets.map(({ resources = [], ...target }) => {
        const at = join(folder, target.path);
        const { exclude = [], dependencies = [], publicHeadersPath = 'include', settings = [], pluginUsages = null } = stated.get(target.name) ?? {};
        const plugins = pluginUsages ?? [];
        const owners = Array.groupBy(
            dependencies.flatMap(({ product }) => Array.fromNullishOr(product)),
            ([used]) => used,
        );
        const flagsFor = (kind: 'c' | 'cxx') =>
            settings
                .filter(({ tool, condition: { config = 'debug', platformNames = [] } = {} }) => tool === kind && config === 'debug' && (platformNames.length === 0 || platformNames.includes('macos')))
                .flatMap(({ kind: { define, headerSearchPath, unsafeFlags } }) => [...Array.fromNullishOr(define).map(({ value }) => `-D${value}`), ...Array.fromNullishOr(headerSearchPath).map(({ value }) => `-I${join(at, value)}`), ...(unsafeFlags?.value ?? [])]);
        const headerRoot = Match.value(target.module_type).pipe(
            Match.when('ClangTarget', () => publicHeadersPath),
            Match.orElse(() => (exclude.includes('include') ? 'include' : undefined)),
        );
        return {
            ...target,
            resources: resources.map(({ path }) => relativize(path)),
            at,
            root: isBenchmarkPackage || target.type === 'test' || target.name === described.name ? root : at,
            product: described.products.findLast(({ targets: members }) => target.type === 'executable' && members.includes(target.name))?.name,
            plist: bundled.find((held) => held === join(at, 'Info.plist')),
            entitlements: bundled.filter((held) => held === join(at, `${target.name}.entitlements`)),
            uses: target.product_dependencies.flatMap((used) => (owners[used] ?? [[used, null]]).map(([, owner]) => ({ used, owner }))),
            publicHeadersPath,
            headerRoot,
            pluginUsages: plugins,
            headers: target.module_type === 'ClangTarget' ? [`-I${join(at, publicHeadersPath)}`] : [],
            cFlags: flagsFor('c'),
            cxxFlags: flagsFor('cxx'),
            inputs: [paths.fileset(at, '**/*'), ...(plugins.length === 0 ? exclude.map((row) => paths.fileset(join(at, row))).flatMap((row) => [`!${row}`, `!${join(row, '**/*')}`]) : []), ...(plugins.length > 0 && (options.metalSources?.length ?? 0) > 0 ? metalInputs(options) : [])],
        };
    });
    const requirements = described.dependencies
        .flatMap(({ url, requirement }) => Array.cartesian(Array.fromNullishOr(url), requirement?.range ?? []))
        .filter(([url, range]) => !isAbsolute(url) && SemVer.equals(range.upper_bound, range.lower_bound.pipe(SemVer.release, SemVer.bumpMajor)))
        .map(([url, { lower_bound: from }]) => ({ package: folder, url, from: SemVer.format(from) }));
    const locals = dumped.dependencies.flatMap(({ fileSystem = [] }) => fileSystem).map(({ identity, path, nameForTargetDependencyResolutionOnly }) => ({ key: (nameForTargetDependencyResolutionOnly ?? identity).toLowerCase(), path }));
    const inputs = ['Package.swift', 'Package@swift-*.swift', '.swiftpm/configuration/*.json'].map((entry) => paths.fileset(folder, entry));
    return { ...bins, file, folder, name, root, title: described.name, built: builder !== undefined, isBenchmarkPackage, platforms: described.platforms, products: described.products, published: files, targets, requirements, locals, inputs };
};

const findProductTargets = ({ products, targets }: DescribedPackage, names: readonly string[]) => targets.filter(({ name }) => products.some((product) => names.includes(product.name) && product.targets.includes(name)));

const linkedTargets = (local: DescribedPackage, products?: readonly string[]) => (products === undefined ? local.targets : findProductTargets(local, products));

// --- [COMPOSITION] ---------------------------------------------------------------------

const base = Plugin({
    module: import.meta.url,
    glob: '**/{Package.swift,*.xcodeproj/project.xcproj,*.xcodeproj/project.pbxproj,*.xcworkspace/contents.xcworkspacedata}',
    options: Options,
    versionActions: true,
    dependencies: true,
    nodes: (_missed, context) =>
        platform === 'darwin'
            ? Effect.gen(function* () {
                  const { options, workspaceRoot, configFiles, glob, isProject, relativize, executor, targetName, resolveOutput, publish } = context;
                  const fs = yield* FileSystem.FileSystem;
                  const allFiles = new Set(configFiles);
                  const manifests = configFiles.filter((file) => basename(file) === 'Package.swift').toSorted();
                  const legacy = configFiles.filter((file) => basename(file) === 'project.pbxproj' && !allFiles.has(join(dirname(file), 'project.xcproj')));
                  const containers = configFiles.filter((file) => basename(file) === 'project.xcproj' || (basename(file) === 'contents.xcworkspacedata' && isPackagePath(dirname(dirname(file))))).toSorted();
                  const marker = (containerPath: string) => containers.find((file) => dirname(file) === containerPath) ?? containerPath;
                  const [{ machine }, { default: which }, { run }, { hashMultiGlobWithWorkspaceContext }, { Analyzer }] = yield* Effect.all(
                      [
                          Effect.promise(() => import('node:os')),
                          Effect.tryPromise({ try: () => import('which'), catch: (cause) => new Cause.UnknownError(cause, 'Failed to load which') }),
                          Effect.tryPromise({ try: () => import('@rasm/process/child/run'), catch: (cause) => new Cause.UnknownError(cause, 'Failed to load @rasm/process/child/run') }),
                          Effect.promise(() => import('nx/src/utils/workspace-context')),
                          Effect.promise(() => import('#/analyzer')),
                      ],
                      { concurrency: 'unbounded' },
                  );
                  const metalPatterns = options.metalSources ?? [];
                  const [developer, swiftBin, toolchains, xcconfig, bundledGlob, metalGlobs] = yield* Effect.all(
                      [
                          Effect.firstSuccessOf([Config.option(Config.NonEmptyString('DEVELOPER_DIR')).pipe(Effect.flatMap(Effect.fromOption)), fs.readLink('/var/db/xcode_select_link'), Effect.map(run(['xcode-select', '--print-path'], { cwd: workspaceRoot }), ({ stdout }) => stdout.trim())]).pipe(
                              Effect.tap(fs.access),
                              Effect.option,
                          ),
                          Effect.tryPromise({ try: () => which('swift', { nothrow: true }), catch: (cause) => new Cause.UnknownError(cause, 'Failed to locate swift') }).pipe(Effect.map(Option.fromNullOr)),
                          Config.option(Config.NonEmptyString('TOOLCHAINS')),
                          Config.option(Config.NonEmptyString('XCODE_XCCONFIG_FILE')),
                          glob(['**/{Info.plist,*.entitlements}']),
                          metalPatterns.length > 0 ? glob(metalPatterns) : Effect.succeed(Array.empty<readonly string[]>()),
                      ],
                      { concurrency: 'unbounded' },
                  );
                  const bundled = bundledGlob[0] ?? [];
                  const metalFiles = Array.dedupe(metalGlobs.flat());
                  const toolchain = Option.all([developer, swiftBin]);
                  const swiftInstalled = Option.match(toolchain, { onNone: Array.empty<string>, onSome: ([dev, swift]) => [join(dev, '..', 'version.plist'), swift] });
                  const xcodeOutcome = yield* Array.isReadonlyArrayEmpty(containers)
                      ? Effect.succeed({ _tag: 'Skipped' as const })
                      : Effect.gen(function* () {
                            yield* developer.pipe(
                                Effect.fromOption,
                                Effect.flatMap((dev) => fs.access(join(dev, 'usr', 'bin', 'xcodebuild'))),
                                Effect.mapError(() => new Cause.NoSuchElementError('xcodebuild absent')),
                            );
                            const binary = yield* Analyzer();
                            const analyzerDir = Analyzer.root(binary);
                            const ownerManifest = findPackageJSON(pathToFileURL(binary));
                            const inWorkspace = paths.isContained(relative(workspaceRoot, analyzerDir)) && ((yield* fs.exists(join(analyzerDir, 'Package.swift'))) || (ownerManifest !== undefined && isProject(relativize(dirname(ownerManifest)))));
                            const stampPatterns = yield* inWorkspace
                                ? Effect.gen(function* () {
                                      const { sources, files } = yield* fs.readFileString(`${binary}.hash`).pipe(
                                          Effect.flatMap(Schema.decodeEffect(Stamp)),
                                          Effect.orElseSucceed(() => ({ sources: Array.empty<string>(), files: { [relativize(`${binary}.hash`)]: '' } })),
                                      );
                                      const found = yield* sources.length > 0 ? glob(sources) : Effect.succeed(Array.empty<readonly string[]>());
                                      const changed = Array.union(found.flat(), Record.keys(files)).filter((file) => files[file] !== hashFile(join(workspaceRoot, file)));
                                      if (Array.isReadonlyArrayNonEmpty(changed)) {
                                          return yield* new Cause.UnknownError(changed, `nx-swift-analyzer predates ${changed.join(', ')}, ${Analyzer.rebuild}`);
                                      }
                                      return [...sources, escapeGlob(relativize(`${binary}.hash`))];
                                  })
                                : Effect.succeed(Array.empty<string>());
                            const cache = new PluginCache<{ readonly stamp: string; readonly raw: string }>(join(paths.dataDirectory(workspaceRoot), 'rasm-nx-swift-xcode.hash'));
                            const envGeneration = getDaemonClientEnvGeneration();
                            const key = hashObject({ containers, workspaceRoot });
                            const [sourceHash = ''] = yield* Effect.tryPromise({
                                try: () => hashMultiGlobWithWorkspaceContext(workspaceRoot, [[XCODE_GLOB, XCODE_AUX_GLOB]]),
                                catch: (cause) => new Cause.UnknownError(cause, 'Failed to hash Xcode container inputs'),
                            });
                            const stamp = hashObject([sourceHash, hashFile(binary)]);
                            const report = yield* Option.fromUndefinedOr(cache.get(key)).pipe(
                                Option.filter((entry) => entry.stamp === stamp),
                                Option.match({
                                    onSome: ({ raw }) => Schema.decodeEffect(AnalyzerReportJson)(raw),
                                    onNone: Effect.fnUntraced(function* () {
                                        const { stdout } = yield* run([binary, 'analyze', ...containers], { cwd: workspaceRoot });
                                        const decoded = yield* Schema.decodeEffect(AnalyzerReportJson)(stdout).pipe(Effect.catchTag('SchemaError', ({ message }) => new Cause.NoSuchElementError(`nx-swift-analyzer report unreadable, ${Analyzer.rebuild}: ${message}`)));
                                        yield* Effect.when(
                                            Effect.sync(() => {
                                                cache.set(key, { stamp, raw: stdout });
                                                cache.writeToDisk();
                                            }),
                                            Effect.sync(() => getDaemonClientEnvGeneration() === envGeneration),
                                        );
                                        return decoded;
                                    }),
                                }),
                            );
                            return { _tag: 'Analyzed' as const, binary, report, stampPatterns };
                        }).pipe(Effect.catchIf(Cause.isNoSuchElementError, ({ message }) => Effect.succeed({ _tag: 'Missing' as const, warning: `no Xcode target from ${containers.join(', ')}: ${message}` })));
                  const analyzerMissing = xcodeOutcome._tag === 'Missing';
                  const analyzerInstalled = xcodeOutcome._tag === 'Analyzed' ? [xcodeOutcome.binary] : Array.empty<string>();
                  const analyzerStampSources = xcodeOutcome._tag === 'Analyzed' ? xcodeOutcome.stampPatterns : Array.empty<string>();
                  const reported = xcodeOutcome._tag === 'Analyzed' ? xcodeOutcome.report.containers : Array.empty<AnalyzerContainerRaw>();
                  const building = (containerPath: string) => {
                      const workspaces = reported.filter((container) => extname(container.path) === '.xcworkspace' && container.projects.includes(containerPath));
                      return Predicate.isTupleOf(workspaces, 1) ? workspaces[0].path : containerPath;
                  };
                  const extraInputs = [...Option.toArray(xcconfig), ...Array.fromNullishOr(options.metalConfig)].map((at) => normalizePath(relative(workspaceRoot, resolve(workspaceRoot, at))));
                  const analyzedContainers = reported.map((container) => {
                      const { path, schemes } = container;
                      const listing = extname(path) === '.xcworkspace';
                      const included = listing ? reported.filter((other) => container.projects.includes(other.path)) : [];
                      const packaging = Array.dedupe(schemes.filter((scheme) => listing && scheme.containers.some(isPackagePath)).map(Struct.get('name')));
                      const held = reported.filter((other) => building(other.path) === path).flatMap(Struct.get('schemes'));
                      const documents = container.buildFiles.filter((at) => paths.isContained(at) && extname(at) === '.icon');
                      return {
                          ...container,
                          inputs: [...container.inputs, ...extraInputs],
                          projects: Array.union(container.projects, included.flatMap(Struct.get('projects'))),
                          buildFiles: Array.union(container.buildFiles, included.flatMap(Struct.get('buildFiles'))),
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
                  const xcodeFailures = xcodeOutcome._tag === 'Analyzed' ? Record.toEntries(xcodeOutcome.report.failures).map(([containerPath, reason]) => [marker(containerPath), new Cause.UnknownError(containerPath, reason)] as const) : Array.empty<readonly [string, Error]>();
                  const packageEntries = yield* Option.isSome(toolchain) && manifests.length > 0
                      ? Effect.gen(function* () {
                            const cache = new PluginCache<{ readonly stamp: string; readonly raw: typeof SwiftPackage.Encoded }>(join(paths.dataDirectory(workspaceRoot), 'rasm-nx-swift-packages.hash'));
                            const envGeneration = getDaemonClientEnvGeneration();
                            const installedStamp = hashObject([...swiftInstalled.map((at) => [at, hashFile(at)]), ['TOOLCHAINS', Option.getOrNull(toolchains)]]);
                            const sourceHashes = yield* Effect.tryPromise({
                                try: () =>
                                    hashMultiGlobWithWorkspaceContext(
                                        workspaceRoot,
                                        manifests.map((file) => [escapeGlob(file), join(escapeGlob(dirname(file)), 'Package@swift-*.swift')]),
                                    ),
                                catch: (cause) => new Cause.UnknownError(cause, 'Failed to hash Swift package manifests'),
                            });
                            const dirtyRef = yield* Ref.make(false);
                            const entries = yield* Effect.forEach(
                                manifests,
                                Effect.fnUntraced(function* (file: string, index: number) {
                                    const folder = dirname(file);
                                    const key = hashObject({ file, workspaceRoot });
                                    const stamp = hashObject([sourceHashes[index] ?? '', installedStamp]);
                                    const raw = yield* Option.fromUndefinedOr(cache.get(key)).pipe(
                                        Option.filter((entry) => entry.stamp === stamp),
                                        Option.match({
                                            onSome: (entry) => Effect.succeed(entry.raw),
                                            onNone: Effect.fnUntraced(function* () {
                                                const swift = (command: string, ...argv: readonly string[]) => Effect.map(run(['swift', command, '--package-path', folder, '--experimental-skip-acquiring-lock', ...argv], { cwd: workspaceRoot }), Struct.get('stdout'));
                                                const bin = (...argv: readonly string[]) => Effect.map(swift('build', ...argv, '--show-bin-path'), (at) => relative(workspaceRoot, at.trim()));
                                                const describedAndDebug = yield* Effect.fromResult(Result.all(yield* Effect.all({ described: swift('package', 'describe', '--type', 'json'), dumped: swift('package', 'dump-package'), debug: bin() }, { concurrency: 'unbounded', mode: 'result' })));
                                                const fresh = { ...describedAndDebug, release: describedAndDebug.debug.endsWith('/debug') ? `${describedAndDebug.debug.slice(0, -'/debug'.length)}/release` : yield* bin('--configuration', 'release') };
                                                cache.set(key, { stamp, raw: fresh });
                                                yield* Ref.set(dirtyRef, true);
                                                return fresh;
                                            }),
                                        }),
                                    );
                                    const decoded = yield* Schema.decodeEffect(SwiftPackage)(raw);
                                    const { files } = yield* fs.readFileString(join(workspaceRoot, folder, 'package.json')).pipe(
                                        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('{}')),
                                        Effect.flatMap(Schema.decodeEffect(PackageFiles)),
                                    );
                                    return { file, decoded, files };
                                }, Effect.result),
                                { concurrency: 'unbounded' },
                            ).pipe(
                                Effect.ensuring(
                                    Effect.when(
                                        Effect.sync(() => cache.writeToDisk()),
                                        Ref.get(dirtyRef).pipe(Effect.map((dirty) => dirty && getDaemonClientEnvGeneration() === envGeneration)),
                                    ),
                                ),
                            );
                            return Array.zip(manifests, entries);
                        })
                      : Effect.succeed([]);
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
                                      relativize,
                                  }),
                              ),
                      }),
                  );
                  const clangHeaderGlobs = Array.dedupe(describedPackages.flatMap(({ targets }) => targets.flatMap(({ at, headerRoot }) => Array.fromNullishOr(headerRoot).map((dir) => join(at, dir, '**/*.h')))));
                  const clangHeaderResults = yield* clangHeaderGlobs.length > 0 ? glob(clangHeaderGlobs) : Effect.succeed(Array.empty<readonly string[]>());
                  const clangHeadersByGlob = new Map(Array.zip(clangHeaderGlobs, clangHeaderResults));
                  const warningPairs: readonly (readonly [string, string])[] = [
                      ...(Option.isNone(toolchain) && manifests[0] !== undefined ? [[manifests[0], `no project from ${manifests.join(', ')}: no Swift toolchain`] as const] : []),
                      ...(xcodeOutcome._tag === 'Missing' && containers[0] !== undefined ? [[containers[0], xcodeOutcome.warning] as const] : []),
                      ...Array.cartesian(
                          describedPackages.flatMap(({ file, targets }) => targets.map(({ at }) => ({ file, at }))),
                          manifests,
                      )
                          .filter(([{ file, at }, inner]) => inner !== file && paths.ancestors(inner).includes(at))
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
                  const graph = Graph.fromSnapshot({ type: 'directed', nodes: nodes.map((data, index) => ({ index, data })), edges: links.map(({ from, to }, index) => ({ index, source: nodes.indexOf(from), target: nodes.indexOf(to), data: undefined })) });
                  const owned = describedPackages.flatMap((local) => local.targets.filter(({ root }) => root !== local.root).map((to) => ({ file: local.file, from: local, to, type: DependencyType.implicit as const })));
                  const edgesByFile = new Map(
                      Record.toEntries(Array.groupBy([...links, ...owned], Struct.get('file'))).map(([file, rows]) => [
                          file,
                          Array.dedupeWith(
                              rows.filter(({ from, to }) => from.root !== to.root).map((row): RawProjectGraphDependency => ({ ...Struct.omit(row, ['from', 'to', 'file']), source: row.from.root, target: row.to.root })),
                              (left, right) => left.source === right.source && left.target === right.target,
                          ),
                      ]),
                  );
                  const reach = (start: readonly PackageGraphNode[]) => [...graph.pipe(Graph.dfs({ start: start.map((node) => nodes.indexOf(node)) }), Graph.values)];
                  const packageAt = (at: string) => Array.fromNullishOr(placed.get(resolve(workspaceRoot, at)));
                  const members = (local: DescribedPackage, products?: readonly string[]) => reach([local, ...linkedTargets(local, products)]);
                  const buildMembers = (local: DescribedPackage, products?: readonly string[]) => reach([local, ...linkedTargets(local, products).filter(({ type }) => type !== 'test')]);
                  const allParts = [
                      ...describedPackages.flatMap((local) => {
                          const { file, folder, name, root, title, built, isBenchmarkPackage, platforms, products, published, targets, requirements, ...bins } = local;
                          const buildTarget = targetName('build');
                          const runExecutor = executor('run');
                          const resolvedLock = paths.fileset(folder, 'Package.resolved');
                          const buildInputs = [...buildMembers(local).flatMap(Struct.get('inputs')), resolvedLock];
                          const testInputs = [...members(local).flatMap(Struct.get('inputs')), resolvedLock];
                          const whole = Array.isReadonlyArrayNonEmpty(products) && products.every(({ type }) => 'executable' in type) && targets.every(({ resources }) => resources.length === 0);
                          const listOutputs = (bin: string) => (whole ? products.map((product) => paths.fileset(join(bin, product.name))) : []);
                          const suite = targets.find(({ type }) => type === 'test');
                          const pinned = ['--package-path', folder, '--force-resolved-versions', '--disable-index-store'] as const;
                          const buildCmd = ['swift', 'build', ...pinned] as const;
                          const releaseCmd = [...buildCmd, '--configuration', 'release'] as const;
                          const hasContainer = analyzedContainers.some((container) => container.root === root);
                          const macosVersion = maxMacosVersion(platforms);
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
                                                options: { runs: [buildCmd], outputs: listOutputs(bins.debug) },
                                                configurations: { release: { runs: [releaseCmd], outputs: listOutputs(bins.release) } },
                                                ...(products.some((product) => published.some((entry) => Glob.match(Glob.make(entry), relative(folder, join(bins.release, product.name))))) && { defaultConfiguration: 'release' }),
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
                                                          inputs: buildInputs,
                                                          options: { runs: [buildCmd] },
                                                          metadata: {
                                                              description: `Checks ${title} by compiling its SwiftPM targets`,
                                                              help: { command: 'swift build --help', example: { args: ['--product', products[0]?.name ?? title] } },
                                                          },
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
                              ...(isBenchmarkPackage
                                  ? [
                                        {
                                            verb: 'bench',
                                            standalone: true,
                                            technology: 'swift' as const,
                                            target: {
                                                executor: executor('bench'),
                                                cache: false,
                                                parallelism: false,
                                                inputs: [...buildInputs, paths.fileset(folder, 'Thresholds/6.4', '**/*')],
                                                options: { packagePath: folder },
                                                defaultConfiguration: 'check',
                                                configurations: {
                                                    ...Record.fromIterableWith(
                                                        targets.filter((target) => target.type === 'executable' && !usesBenchmarkPlugin(target.pluginUsages)),
                                                        (target) => [target.name.replace(/(?<=.)Host$/u, '').toLowerCase(), { mode: 'executable', executable: target.name }] as const,
                                                    ),
                                                    check: { mode: 'benchmark', subcommand: 'check' },
                                                    update: { mode: 'benchmark', subcommand: 'update' },
                                                    stacks: { mode: 'benchmark', subcommand: 'stacks' },
                                                },
                                                metadata: {
                                                    description: `Runs Release benchmarks for ${title} via ordo-one/benchmark and companion executables`,
                                                    help: { command: 'swift package benchmark --help', example: { options: { subcommand: 'check' } } },
                                                },
                                            },
                                        },
                                    ]
                                  : []),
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
                              commands: [['swift', 'package', '--package-path', folder, 'clean']],
                              cwd: '.',
                              cacheCommands: [['swift', 'package', '--package-path', folder, 'reset']],
                              metadata: {
                                  description: `Removes the build artifacts of ${title}, and under configuration cache its whole build folder, dependency checkouts included`,
                                  help: { command: 'swift package clean --help', example: {} },
                              },
                          };
                          const tidyTargets = (target: DescribedPackage['targets'][number]): readonly TargetPart[] => {
                              const reached = reach([target]);
                              const reachedHeaders = reached.flatMap((node) => ('headers' in node ? node.headers : []));
                              const cSources = target.sources.filter((source) => ['.c', '.m'].includes(extname(source).toLowerCase())).map((source) => join(target.at, source));
                              const cxxSources = target.sources.filter((source) => ['.cc', '.cpp', '.cxx', '.mm'].includes(extname(source).toLowerCase())).map((source) => join(target.at, source));
                              const headerFiles = UndefinedOr.match(target.headerRoot, { onUndefined: Array.empty<string>, onDefined: (dir) => clangHeadersByGlob.get(join(target.at, dir, '**/*.h')) ?? [] });
                              const excludedHeaders = target.module_type === 'ClangTarget' ? [] : Array.fromNullishOr(target.headerRoot);
                              const headerStd = target.cFlags.some((flag) => flag.startsWith('-std=')) ? [] : (['-std=c23'] as const);
                              const headerFilter = `--header-filter=(?:^|/)${RegExp.escape(target.at)}/`;
                              const lint = (...extra: readonly string[]) => ({
                                  sdk: 'macosx',
                                  runs: [
                                      ...(cSources.length > 0 ? [['clang-tidy', '--experimental-custom-checks', '--checks=custom-*', '--quiet', ...extra, ...cSources, '--', ...reachedHeaders, ...target.cFlags, ...macosFlag] as const] : []),
                                      ...(cxxSources.length > 0 ? [['clang-tidy', '--experimental-custom-checks', '--checks=custom-*', '--quiet', headerFilter, ...extra, ...cxxSources, '--', ...reachedHeaders, ...target.cxxFlags, ...macosFlag] as const] : []),
                                      ...(headerFiles.length > 0
                                          ? [['clang-tidy', '--experimental-custom-checks', '--checks=custom-*', '--quiet', ...extra, ...headerFiles, '--', '-x', 'c-header', ...headerStd, ...reachedHeaders, ...excludedHeaders.map((dir) => `-I${join(target.at, dir)}`), ...target.cFlags, ...macosFlag] as const]
                                          : []),
                                  ],
                              });
                              return target.headerRoot === undefined || (cSources.length === 0 && cxxSources.length === 0 && headerFiles.length === 0)
                                  ? []
                                  : [
                                        {
                                            verb: 'check',
                                            technology: 'swift',
                                            target: {
                                                executor: runExecutor,
                                                cache: true,
                                                inputs: [
                                                    ...bins.inputs,
                                                    ...reached.flatMap((node) => node.inputs),
                                                    ...excludedHeaders.map((dir) => paths.fileset(join(target.at, dir), '**/*.h')),
                                                    ...paths.ancestorsOrSelf(target.at).map((at) => paths.fileset(at, '.clang-tidy')),
                                                    { runtime: 'clang-tidy --version' },
                                                    { runtime: 'xcrun --sdk macosx --show-sdk-build-version' },
                                                ],
                                                options: lint(),
                                            },
                                        },
                                        { verb: 'fix', technology: 'swift', target: { executor: runExecutor, options: lint('--fix', '--warnings-as-errors=-*') } },
                                    ];
                          };
                          const main = targets.find((target) => target.name === title);
                          const modules = isBenchmarkPackage ? [] : targets.filter((target) => target.type !== 'test' && target.name !== title).map((target) => ({ name: target.name, root: target.at, target, rows: tidyTargets(target), clean: undefined }));
                          return [{ name, root, target: main, rows: [...packageTargets, ...Array.fromNullishOr(main).flatMap(tidyTargets)], clean: packageClean }, ...modules].map(({ target, rows, clean, ...part }): ProjectPart => {
                              const product = isBenchmarkPackage ? undefined : target?.product;
                              const plist = target?.plist;
                              const entitlements = target?.entitlements ?? [];
                              const shared = { file, name: part.name, root: part.root, technology: 'swift' as const, feed: undefined, buildFiles: [], clean };
                              return UndefinedOr.match(product, {
                                  onUndefined: () => ({ ...shared, manifest: undefined, targets: rows }),
                                  onDefined: (productName) => {
                                      const productInputs = [...buildMembers(local, [productName]).flatMap(Struct.get('inputs')), resolvedLock];
                                      const signed = { run: [...releaseCmd, '--product', productName], sign: ['codesign', '--force', '--options', 'runtime', ...entitlements.flatMap((at) => ['--entitlements', at])] };
                                      const installRow: TargetPart = {
                                          verb: 'install',
                                          technology: 'swift',
                                          target: { executor: executor('install'), inputs: productInputs, options: { products: [{ ...signed, product: productName }] }, metadata: { help: { command: 'swift build --help', example: { args: ['--jobs', '4'] } } } },
                                      };
                                      return UndefinedOr.match(plist, {
                                          onUndefined: () => ({ ...shared, manifest: undefined, targets: [...rows, installRow] }),
                                          onDefined: (plistPath) => {
                                              const productDir = options.outputPath === undefined ? bins.release : join(resolveOutput(options.outputPath, part.root, part.name), 'products', productName);
                                              const packOutput = paths.fileset(join(productDir, `${productName}.zip`));
                                              const packRow: TargetPart = {
                                                  verb: 'pack',
                                                  release: true,
                                                  technology: 'swift',
                                                  target: {
                                                      executor: executor('pack'),
                                                      cache: true,
                                                      ...(part.root === root && !built && { dependsOn: [buildTarget] }),
                                                      inputs: [paths.fileset(plistPath), ...productInputs, { env: 'ASC_API_KEY_ID' }],
                                                      options: { products: [{ ...signed, executable: join(bins.release, productName), folder: productDir }], outputs: [packOutput] },
                                                      configurations: { release: { release: true, outputs: [packOutput] } },
                                                      metadata: { help: { command: 'man ditto', example: { args: ['--norsrc'] } } },
                                                  },
                                              };
                                              return { ...shared, manifest: relative(part.root, plistPath), targets: [...rows, installRow, packRow] };
                                          },
                                      });
                                  },
                              });
                          });
                      }),
                      ...analyzedContainers.map((container): ProjectPart => {
                          const { path, schemes, projects, products, file, root, name, built, located, documents, masters } = container;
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
                          const cloned = join(relative(workspaceRoot, paths.dataDirectory(workspaceRoot)), 'xcode-packages', path);
                          const destination = ['-destination', `platform=macOS,arch=${machine()},variant=macos`] as const;
                          const generic = ['-destination', 'generic/platform=macOS'] as const;
                          const invoke = (action: string, scheme: string, ...extra: readonly string[]): Array.NonEmptyReadonlyArray<string> => ['xcodebuild', action, ...flags, '-onlyUsePackageVersionsFromResolvedFile', '-scheme', scheme, ...extra];

                          const packages = projects.flatMap((at) => packageAt(at).map((local) => ({ ...Struct.pick(local, ['folder', 'name', 'platforms']), buildMembers: buildMembers(local, products[at]), testMembers: members(local, products[at]) })));
                          const seed = packages.map(({ folder }) => join(folder, 'Package.resolved')).at(0);
                          const configured = Record.fromIterableWith(container.configurations, (configuration) => [configuration, ['-configuration', configuration]] as const);
                          const launches = Array.dedupe(schemes.flatMap(({ launch }) => Array.fromNullishOr(launch)));
                          const launched = Predicate.isTupleOf(launches, 1) ? { defaultConfiguration: launches[0].toLowerCase() } : {};
                          const builds = schemes.map((scheme) => invoke('build', scheme.name, ...destination));
                          const analyzes = schemes.map((scheme) => invoke('analyze', scheme.name, ...destination));
                          const containerBuildMembers = packages.flatMap(Struct.get('buildMembers'));
                          const resourceShaders = Array.dedupe(containerBuildMembers.filter((member) => 'resources' in member).flatMap(({ resources }) => resources)).filter((at) => extname(at) === '.metal');
                          const compilesShaders = resourceShaders.length > 0 || containerBuildMembers.some((member) => 'type' in member && (member.type === 'plugin' || member.pluginUsages.length > 0));
                          const shaders = extname(path) === '.xcworkspace' && compilesShaders ? Array.dedupe([...resourceShaders, ...metalFiles]) : [];
                          const macosFlag = Array.fromNullishOr(maxMacosVersion(packages.flatMap(Struct.get('platforms')))).map((version) => `-mmacosx-version-min=${version}`);
                          const shaderIncludes = Array.dedupe([...(options.metalIncludes ?? []).map((dir) => `-I${dir}`), ...containerBuildMembers.flatMap((member) => ('headers' in member ? member.headers : []))]);
                          const shaderAnalyses = Array.fromNullishOr(options.metalConfig).flatMap((config) =>
                              Array.match(shaders, {
                                  onEmpty: Array.empty,
                                  onNonEmpty: (held): readonly Array.NonEmptyReadonlyArray<string>[] => [['xcrun', '-sdk', 'macosx', 'metal', '--config', config, ...macosFlag, ...shaderIncludes, '-x', 'metal', '--analyze', ...held]],
                              }),
                          );
                          const archives = schemes.flatMap(({ name: scheme, archive, launch }) => Array.fromNullishOr(archive).map((held) => ({ scheme, launch, ...held })));
                          const archived = Array.cartesianWith(Array.fromNullishOr(resolvedOutput), archives, (at, { scheme, configuration, feed }) => {
                              const archive = join(at, 'archives', scheme, `${scheme}.xcarchive`);
                              const packageDir = join(at, 'packages', scheme);
                              return {
                                  feed,
                                  archive,
                                  packageDir,
                                  archiveOutput: paths.fileset(archive),
                                  zipOutput: paths.fileset(packageDir, '*.zip'),
                                  dmgOutput: paths.fileset(packageDir, '*.dmg'),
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

                          const basePaths = [...container.inputs, lock, ...Array.fromNullishOr(seed), ...(isWorkspace ? [join(built, 'contents.xcworkspacedata')] : [])].filter(paths.isContained);
                          const buildFiles = container.buildFiles.filter(paths.isContained);
                          const sharedTail = [...buildFiles.flatMap((at) => [escapeGlob(at), join(escapeGlob(at), '**/*')]).flatMap((output) => [join('{workspaceRoot}', output), { dependentTasksOutputFiles: output }]), { runtime: 'xcodebuild -version' }] as const;
                          const testInputs = ['{projectRoot}/**/*', ...basePaths.map((at) => paths.fileset(at)), ...packages.flatMap(Struct.get('testMembers')).flatMap(Struct.get('inputs')), ...sharedTail];
                          const buildInputs = ['{projectRoot}/**/*', '!{projectRoot}/**/*.xctestplan', ...basePaths.filter((at) => extname(at) !== '.xctestplan').map((at) => paths.fileset(at)), ...packages.flatMap(Struct.get('buildMembers')).flatMap(Struct.get('inputs')), ...sharedTail];

                          const syncGenerators = schemes.some((scheme) => scheme.containers.every(isPackagePath)) ? [executor('package-schemes')] : undefined;
                          const ranBase = { executor: executor('run'), cache: true, parallelism: false, ...(syncGenerators !== undefined && { syncGenerators }) };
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
                                  inputs: [paths.fileset(folder, '**/*')],
                                  outputs: documents.map((document) => paths.fileset(document)),
                                  options: { documents },
                                  metadata: { description: 'Writes each Icon Composer document the project builds from the mark master in its icons folder' },
                              },
                          }));
                          const generating = codegen.map(Struct.get('name'));
                          const compiling = [...(released ? [`^${buildTarget}`] : []), ...generating];

                          const targets: TargetPart[] = [
                              ...codegen,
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
                                                inputs: Array.match(shaderAnalyses, { onEmpty: () => buildInputs, onNonEmpty: () => [...buildInputs, ...metalInputs(options)] }),
                                                ...(Array.isReadonlyArrayNonEmpty(compiling) && { dependsOn: compiling }),
                                                options: { runs: [...analyzes, ...shaderAnalyses] },
                                                configurations: Record.mapEntries(configured, (added, variant) => [variant.toLowerCase(), { runs: [...analyzes.map((argv) => [...argv, ...added]), ...shaderAnalyses] }]),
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
                                                dependsOn: [buildTarget],
                                                options: configureTests(defaults),
                                                ...(resolvedOutput !== undefined && maxTestResults > 0 && { outputs: Array.makeBy(maxTestResults, (index) => `{options.results.${index}}`) }),
                                                configurations: { ...Record.mapEntries({ ...configured, ...SANITIZERS }, (added, variant) => [variant.toLowerCase(), configureTests(defaults, added, variant)]), ...Record.map(plans, (rows) => configureTests(rows)) },
                                                ...launched,
                                                metadata: { description: 'Tests the default test plan of each shared scheme, or a non-default plan under the configuration of its lowercase name', help: { command: 'xcodebuild test -help', example: { args: ['-parallel-testing-enabled', 'YES'] } } },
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
                                                cache: true,
                                                parallelism: false,
                                                dependsOn: [buildTarget, `^${buildTarget}`],
                                                inputs: [...buildInputs, { dependentTasksOutputFiles: '**/*' }, paths.fileset(options.exportOptions ?? join('.config', 'xcode', 'ExportOptions.plist')), { env: 'ASC_API_KEY_ID' }],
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

                          return { file, root, name, technology: 'xcode', manifest: released && archived.length > 0 ? relative(root, file) : undefined, feed: feeds[0], buildFiles, targets, clean };
                      }),
                  ];
                  const [validGroups, conflictGroups] = Array.partition(Record.toEntries(Array.groupBy(allParts, Struct.get('root'))), (entry) => (entry[1].every(({ name }) => name === entry[1][0].name) ? Result.succeed(entry) : Result.fail(entry)));
                  const failures = new Map<string, Error>([
                      ...legacy.map((file) => [file, new Cause.UnknownError(file, `${file}: no project.xcproj beside it`)] as const),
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
                                  return at === entry || !paths.isWorkspacePath(at) ? Result.failVoid : Result.succeed({ entry, fileset: type === 'Directory' ? paths.fileset(at, '**/*') : paths.fileset(at) });
                              }),
                              Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Result.failVoid)),
                          ),
                      { concurrency: 'unbounded' },
                  );
                  const linked = { sources: Array.dedupe(symlinks.map(({ entry }) => escapeGlob(entry))), listings: Array.dedupe([...listed, ...metalPatterns, ...clangHeaderGlobs]) };
                  const matched = new Map<string, readonly (typeof symlinks)[number][]>();
                  const assembled = validGroups.map(([root, group]) => {
                      const owner = group.find(({ technology }) => technology === 'xcode') ?? group[0];
                      const manifest = owner.manifest ?? group.flatMap((part) => Array.fromNullishOr(part.manifest))[0];
                      const feed = owner.feed ?? group.flatMap((part) => Array.fromNullishOr(part.feed))[0];
                      const cleanParts = group.flatMap((part) => Array.fromNullishOr(part.clean));
                      const buildFiles = Array.dedupe(group.flatMap(Struct.get('buildFiles')));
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
                                      .flatMap(paths.ancestorsOrSelf),
                              );
                              return rows.some(({ target }) => target.inputs !== undefined) ? [...Array.dedupe(stated.filter((input) => !(Predicate.isString(input) && input.startsWith('!') && held.has(input.slice(1).replace(/\/\*\*\/\*$/u, ''))))), SWIFT_RUNTIME] : undefined;
                          },
                      );
                      return {
                          owner,
                          project: {
                              name: owner.name,
                              metadata: { technologies: Array.dedupe(group.map(Struct.get('technology'))), platforms: ['darwin'], ...(buildFiles.length > 0 && { buildFiles }) },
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
                                                  .map((input) => posix.relative('{workspaceRoot}', input.replace(/^!/u, '').replace('{projectRoot}', paths.fileset(root))))
                                                  .filter(paths.isContained)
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
                  const containerEdgesByFile = new Map(
                      analyzedContainers.map(
                          ({ file, root, projects, products }) =>
                              [
                                  file,
                                  Array.dedupeWith(
                                      projects
                                          .flatMap((at) => packageAt(at).map((local) => [local, products[at]] as const))
                                          .filter(([local]) => local.root !== root)
                                          .flatMap(([local, named]) => linkedTargets(local, named))
                                          .filter((target) => target.root !== root)
                                          .map((target): RawProjectGraphDependency => ({ source: root, target: target.root, type: DependencyType.implicit })),
                                      (left, right) => left.source === right.source && left.target === right.target,
                                  ),
                              ] as const,
                      ),
                  );
                  const containerEntryFor = (file: string) =>
                      analyzerMissing
                          ? { warnings: warningsFor(file) }
                          : {
                                projects: projectsByOwnerFile.get(file) ?? {},
                                edges: containerEdgesByFile.get(file) ?? [],
                                sources: Array.dedupe([
                                    XCODE_GLOB,
                                    XCODE_AUX_GLOB,
                                    ...analyzerStampSources,
                                    ...(analyzedContainers.find((container) => container.file === file)?.projects ?? []).flatMap((at) => packageAt(at).flatMap(({ folder }) => [escapeGlob(join(folder, 'Package.swift')), join(escapeGlob(folder), 'Package@swift-*.swift'), escapeGlob(join(folder, 'package.json'))])),
                                    ...linked.sources,
                                ]),
                                listings: linked.listings,
                                installed: [...analyzerInstalled, ...swiftInstalled],
                                environment: ['XCODE_XCCONFIG_FILE', 'DEVELOPER_DIR', 'TOOLCHAINS'],
                                warnings: warningsFor(file),
                            };
                  return (file: string) =>
                      UndefinedOr.match(failures.get(file), {
                          onDefined: Effect.fail,
                          onUndefined: () =>
                              Match.value(basename(file)).pipe(
                                  Match.when('Package.swift', () =>
                                      Option.match(toolchain, {
                                          onNone: () => ({ warnings: warningsFor(file) }),
                                          onSome: () => ({
                                              projects: projectsByOwnerFile.get(file) ?? {},
                                              edges: edgesByFile.get(file) ?? [],
                                              sources: Array.dedupe([
                                                  escapeGlob(file),
                                                  join(escapeGlob(dirname(file)), 'Package@swift-*.swift'),
                                                  escapeGlob(join(dirname(file), 'package.json')),
                                                  join(escapeGlob(dirname(file)), '**', 'Package.swift'),
                                                  join(escapeGlob(dirname(file)), '**', '{Info.plist,*.entitlements}'),
                                                  XCODE_GLOB,
                                                  '**/*.xcscheme',
                                                  ...Option.fromUndefinedOr(placed.get(resolve(workspaceRoot, dirname(file))))
                                                      .pipe(
                                                          Option.map((local) => reach([local]).filter((node): node is DescribedPackage => !('type' in node))),
                                                          Option.getOrElse(Array.empty<DescribedPackage>),
                                                      )
                                                      .flatMap(({ folder, file: depFile }) => [escapeGlob(depFile), join(escapeGlob(folder), 'Package@swift-*.swift'), escapeGlob(join(folder, 'package.json'))]),
                                                  ...linked.sources,
                                              ]),
                                              listings: linked.listings,
                                              installed: [...swiftInstalled, ...analyzerInstalled],
                                              environment: ['DEVELOPER_DIR', 'TOOLCHAINS'],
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

const plugin: typeof base = {
    ...base,
    createDependencies: (options, context) => {
        const consumers = Record.collect(context.projects, (name, data) =>
            Schema.decodeUnknownOption(BuildFilesMetadata)(data.metadata).pipe(
                Option.filter(({ technologies, buildFiles }) => technologies.includes('xcode') && buildFiles.length > 0),
                Option.map(({ buildFiles }) => buildFiles.map((at) => ({ source: name, at }))),
                Option.getOrElse(Array.empty<{ readonly source: string; readonly at: string }>),
            ),
        ).flat();
        const producers = Array.match(consumers, {
            onEmpty: () => Promise.resolve(Array.empty<RawProjectGraphDependency>()),
            onNonEmpty: (list) =>
                import('@nx/devkit').then(({ getOutputsForTargetAndConfiguration }) => {
                    const outputs = Record.collect(context.projects, (name, data) =>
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
                        Array.dedupe(outputs.filter(({ name, output, covering }) => name !== source && (Glob.match(covering, at) || paths.ancestorsOrSelf(output).includes(at))).map(Struct.get('name'))).map((target): RawProjectGraphDependency => ({ source, target, type: DependencyType.implicit })),
                    );
                }),
        });
        return Promise.all([Promise.resolve(base.createDependencies?.(options, context) ?? []), producers]).then(([edges, extra]) => [...edges, ...extra]);
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
