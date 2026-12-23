import { basename, dirname, extname, isAbsolute, join, posix, relative, resolve } from 'node:path';
import { platform } from 'node:process';
import { pathToFileURL } from 'node:url';
import { DependencyType, escapeGlob, getOutputsForTargetAndConfiguration, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Xcconfig } from '@rasm/nx/xcconfig';
import { Array, Cause, Config, Effect, FileSystem, Function, Glob, Match, Option, Order, Predicate, Record, RegExp, Result, Schema, SemVer, Struct, UndefinedOr } from 'effect';
import type { SwiftPackage } from '#/swift-package';
import { XcodeProject } from '#/xcode-project';

// --- [VALUES] --------------------------------------------------------------------------

const METAL_HOST = 'metal' as const;
const FRAMEWORK_HOSTS: Record.ReadonlyRecord<string, Host> = { Metal: METAL_HOST, MetalFX: METAL_HOST, Vision: 'vision' };
const WORKSPACE_SCHEME_GLOB = '**/{*.xcworkspace/contents.xcworkspacedata,*.xcworkspace/xcshareddata/xcschemes/*.xcscheme}';
const APPLE_TOOLCHAIN = [{ runtime: 'xcrun --sdk macosx swift-frontend -print-target-info | plutil -extract compilerVersion raw - && xcrun --sdk macosx --show-sdk-build-version && uname -sm' }, { env: 'TOOLCHAINS' }, { env: 'EXTERNAL_TOOLCHAINS_DIR' }] as const;
const SANITIZERS = { asan: ['-enableAddressSanitizer', 'YES', '-enableUndefinedBehaviorSanitizer', 'YES'], tsan: ['-enableThreadSanitizer', 'YES'] } as const;
const STANDARD_FLAG = /^--?std=/v;
const C_FAMILY_SOURCES = [
    { extensions: ['.c'], language: 'c', flags: [] },
    { extensions: ['.m'], language: 'c', flags: ['-fobjc-arc', '-fmodules'] },
    { extensions: ['.C', '.cc', '.cp', '.cpp', '.cxx', '.c++', '.cppm', '.ixx'], language: 'cxx', flags: [] },
    { extensions: ['.mm'], language: 'cxx', flags: ['-fobjc-arc', '-fmodules', '-fno-cxx-modules'] },
] as const;
const C_FAMILY_EXTENSIONS = new Set<string>(C_FAMILY_SOURCES.flatMap(({ extensions }) => extensions));
const CXX_HEADERS = ['.H', '.hh', '.hpp', '.hxx', '.h++'];
const CLANG_HEADER_GLOB = `**/*{.h,${CXX_HEADERS.join(',')}}`;
const SPARKLE_CREDENTIALS = ['SPARKLE_ED_PRIVATE_KEY', 'SPARKLE_REMOTE'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

type DescribedPackage = ReturnType<typeof describePackage>;
type PackageGraphNode = DescribedPackage | DescribedPackage['targets'][number];
type CleanContribution = Plugin['CleanContribution'];
type TargetRow = Plugin['TargetRow'];
type AnalyzedContainer = Effect.Success<ReturnType<typeof XcodeProject.analyze>>['containers'][number];
type AnalyzedScheme = AnalyzedContainer['schemes'][number];
type Host = 'metal' | 'vision';

interface ProjectPart {
    readonly file: string;
    readonly root: string;
    readonly name: string;
    readonly technology: 'swift' | 'xcode';
    readonly targets: readonly TargetRow[];
    readonly manifest?: string | undefined;
    readonly feed?: string | undefined;
    readonly buildFiles?: readonly string[];
    readonly clean?: CleanContribution | undefined;
    readonly hosted?: { readonly host: Host; readonly deps: readonly string[] };
    readonly bench?: { readonly host: Host | undefined };
    readonly host?: Host | undefined;
}

const Options = Schema.Struct({
    outputPath: Schema.optionalKey(Schema.NonEmptyString),
    exportOptions: Schema.optionalKey(Schema.NonEmptyString),
    targetInputs: Schema.Record(Schema.NonEmptyString, Schema.NonEmptyArray(Schema.Union([Schema.NonEmptyString, Schema.Struct({ runtime: Schema.NonEmptyString })]))).pipe(Schema.optionalKey),
    swiftlint: Schema.optionalKey(Schema.NonEmptyString),
});
const PackageFiles = Schema.fromJsonString(Schema.Struct({ files: Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }));
const decodeBuildFiles = Schema.decodeUnknownOption(Schema.Struct({ buildFiles: Schema.NonEmptyArray(Schema.String) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPackagePath = (at: string) => extname(at) !== '.xcodeproj';
const isNativeTarget = (moduleType: string) => moduleType === 'SystemLibraryTarget' || moduleType === 'ClangTarget';
const usesPlugin = (pluginUsages: SwiftPackage['targets'][number]['pluginUsages'], name: string) => pluginUsages.some(({ plugin }) => plugin?.[0] === name);
const findProductTargets = ({ products, targets }: DescribedPackage, names: readonly string[]) => targets.filter(({ name }) => products.some((product) => names.includes(product.name) && product.targets.includes(name)));
const linkedTargets = (local: DescribedPackage, products?: readonly string[]) => (products === undefined ? local.targets : findProductTargets(local, products));

const HEADER_ROOTS: Record.ReadonlyRecord<string, (at: string, publicHeadersPath?: string) => string> = { ClangTarget: (at, pub) => join(at, pub ?? 'include'), SystemLibraryTarget: Function.identity };

const describePackage = ({
    file,
    decoded,
    files,
    packageManifest,
    listings,
    bundled,
    builder,
    options,
}: {
    readonly file: string;
    readonly decoded: SwiftPackage;
    readonly files: readonly string[];
    readonly packageManifest: readonly string[];
    readonly listings: readonly string[];
    readonly bundled: readonly string[];
    readonly builder: { readonly name: string; readonly root: string } | undefined;
    readonly options: typeof Options.Type;
}) => {
    const folder = dirname(file);
    const { name, root } = builder ?? { name: decoded.name, root: folder };
    const standards = { c: decoded.cLanguageStandard, cxx: decoded.cxxLanguageStandard };
    const isBenchmarkPackage = decoded.targets.some(({ pluginUsages }) => usesPlugin(pluginUsages, 'BenchmarkPlugin'));
    const plugins = new Set(decoded.targets.filter(({ type }) => type === 'plugin').map(Struct.get('name')));
    const executables = decoded.products.filter(({ type }) => 'executable' in type);
    const manifests = ['Package.swift', 'Package@swift-*.swift', '.swiftpm/configuration/*.json'].map((entry) => NxWorkspace.fileset(folder, entry));
    const targets = decoded.targets.map((target) => {
        const at = NxWorkspace.normalizeRoot(posix.join(folder, target.path));
        const debugSettings = target.settings.filter(({ condition: { config = 'debug', platformNames = [] } = {} }) => config === 'debug' && (platformNames.length === 0 || platformNames.includes('macos')));
        const flagsFor = (language: 'c' | 'cxx') =>
            debugSettings.filter(({ tool }) => tool === language).flatMap(({ kind: { define, headerSearchPath, unsafeFlags } }) => [...Array.fromNullishOr(define).map(({ value }) => `-D${value}`), ...Array.fromNullishOr(headerSearchPath).map(({ value }) => `-I${join(at, value)}`), ...(unsafeFlags?.value ?? [])]);
        const cFlags = flagsFor('c');
        const cxxFlags = flagsFor('cxx');
        const nonStandard = (flag: string) => !STANDARD_FLAG.test(flag);
        const compilerFlags = Record.map({ c: cFlags, cxx: cxxFlags }, (flags, language) => [
            ...(language === 'cxx' ? cFlags.filter(nonStandard) : []),
            ...flags.filter(nonStandard),
            ...Array.fromNullishOr(flags.findLast((flag) => STANDARD_FLAG.test(flag)) ?? UndefinedOr.map(standards[language], (standard) => `-std=${standard}`)),
        ]);
        const headerRoot = HEADER_ROOTS[target.moduleType]?.(at, target.publicHeadersPath);
        const headerInputs = Array.dedupe(debugSettings.flatMap(({ kind: { headerSearchPath } }) => Array.fromNullishOr(headerSearchPath).map(({ value }) => join(at, value))))
            .filter(NxWorkspace.isWorkspacePath)
            .map((dir) => NxWorkspace.fileset(dir, '**/*.{h,hh,hpp,hxx,inl,ipp,modulemap,apinotes,tpp}'));
        const excluded = (target.pluginUsages.length === 0 ? target.exclude : []).map((row) => join(at, row)).filter((path) => headerRoot === undefined || !NxWorkspace.isContained(relative(headerRoot, path)));
        const [ownPlugins, foreignPlugins] = Array.partition(
            target.pluginUsages.flatMap(({ plugin }) => Array.fromNullishOr(plugin)),
            ([used, owner]) => (owner === null && plugins.has(used) ? Result.succeed(used) : Result.fail({ used, owner })),
        );
        const isBenchSuite = isBenchmarkPackage && target.type === 'executable';
        const linkedFrameworks = new Set(target.settings.flatMap(({ tool, kind: { linkedFramework } }) => (tool === 'linker' ? Array.fromNullishOr(linkedFramework?.value) : [])));
        const linkedHost = Record.toEntries(FRAMEWORK_HOSTS).find(([framework]) => linkedFrameworks.has(framework))?.[1];
        return {
            ...target,
            at,
            root: isBenchSuite || (!isBenchmarkPackage && target.type !== 'test' && target.name !== decoded.name) ? at : root,
            bench: isBenchSuite ? { gated: usesPlugin(target.pluginUsages, 'BenchmarkPlugin'), linked: linkedHost } : undefined,
            product: !isBenchmarkPackage && target.type === 'executable' ? executables.findLast(({ targets: members }) => members.includes(target.name))?.name : undefined,
            plist: bundled.find((held) => held === join(at, 'Info.plist')),
            entitlements: bundled.filter((held) => held === join(at, `${target.name}.entitlements`)),
            uses: [...target.productDependencies, ...foreignPlugins],
            builds: [...target.targetDependencies, ...ownPlugins],
            headerRoot,
            host: target.type === 'test' ? linkedHost : undefined,
            headers: Array.fromNullishOr(headerRoot).map((dir) => `-I${dir}`),
            compilerFlags,
            inputs: [
                ...manifests,
                NxWorkspace.fileset(at, '**/*'),
                ...(target.resources.some((path) => extname(path) === '.md') ? [] : [`!${NxWorkspace.fileset(at, '**/*.md')}`]),
                ...excluded.flatMap((row) => [`!${NxWorkspace.fileset(row)}`, `!${NxWorkspace.fileset(row, '**/*')}`]),
                ...headerInputs,
                ...Option.getOrElse(Record.get(options.targetInputs ?? {}, at), Array.empty).map((input) => (Predicate.isString(input) ? NxWorkspace.fileset(input) : input)),
                ...target.pkgConfig.map((library) => ({ runtime: `pkg-config --modversion ${library} && pkg-config --cflags --libs ${library}` })),
            ],
        };
    });
    const requirements = decoded.remoteDependencies
        .flatMap(({ url, ranges }) => ranges.map((range) => [url, range] as const))
        .filter(([url, range]) => !isAbsolute(url) && [SemVer.bumpMajor, SemVer.bumpMinor].some((bump) => SemVer.equals(range.upperBound, bump(SemVer.release(range.lowerBound)))))
        .map(([url, { lowerBound }]) => ({ package: folder, url, from: SemVer.format(lowerBound) }));
    return {
        file,
        folder,
        name,
        root,
        title: decoded.name,
        built: builder !== undefined,
        isBenchmarkPackage,
        hasRemoteDependencies: decoded.remoteDependencies.some(({ url }) => !isAbsolute(url)),
        platforms: decoded.platforms,
        products: decoded.products,
        published: files,
        targets,
        requirements,
        locals: decoded.localDependencies,
        inputs: manifests,
        sources: [escapeGlob(file), join(escapeGlob(folder), 'Package@swift-*.swift'), ...packageManifest.map(escapeGlob)],
        listings,
    };
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/{Package.swift,*.xcodeproj/project.xcproj,*.xcodeproj/project.pbxproj,*.xcworkspace/contents.xcworkspacedata}',
    options: Options,
    versionActions: true,
    dependencies: ({ projects }) => {
        const consumers = Record.collect(projects, (name, data) =>
            decodeBuildFiles(data.metadata).pipe(
                Option.map(({ buildFiles }) => buildFiles.map((at) => ({ source: name, at }))),
                Option.getOrElse(Array.empty<{ readonly source: string; readonly at: string }>),
            ),
        ).flat();
        return Array.match(consumers, {
            onEmpty: Array.empty<RawProjectGraphDependency>,
            onNonEmpty: (list) => {
                const outputs = Record.collect(projects, (name, data) =>
                    Record.collect(
                        Record.filter(data.targets ?? {}, ({ outputs: o }) => o !== undefined),
                        (target, { configurations = {} }) =>
                            [{}, ...Record.keys(configurations).map((configuration) => ({ configuration }))]
                                .flatMap((selected) => getOutputsForTargetAndConfiguration({ project: name, target, ...selected }, {}, { name, type: 'lib', data }))
                                .flatMap((output) => (output.startsWith('!') ? [] : [{ name, output, covering: Glob.make(`${output}{,/**}`, { dot: true }) }])),
                    ).flat(),
                ).flat();
                return list.flatMap(({ source, at }) =>
                    Array.dedupe(outputs.filter(({ name, output, covering }) => name !== source && (Glob.match(covering, at) || NxWorkspace.ancestorsOrSelf(output).includes(at))).map(Struct.get('name'))).map((target): RawProjectGraphDependency => ({ source, target, type: DependencyType.implicit })),
                );
            },
        });
    },
    nodes: (_missed, context) =>
        platform === 'darwin'
            ? Effect.gen(function* () {
                  const { options, workspaceRoot, configFiles, glob, relativize, executor, targetName, resolveOutput, publish, upgrade, cacheRoot } = context;
                  const fs = yield* FileSystem.FileSystem;
                  const compilation = { weight: context.cores };
                  const allFiles = new Set(configFiles);
                  const manifests = configFiles.filter((file) => basename(file) === 'Package.swift').toSorted();
                  const legacyProjects = configFiles.filter((file) => basename(file) === 'project.pbxproj' && !allFiles.has(join(dirname(file), 'project.xcproj')));
                  const containerFiles = configFiles.filter((file) => basename(file) === 'project.xcproj' || (basename(file) === 'contents.xcworkspacedata' && isPackagePath(dirname(dirname(file))))).toSorted();
                  const markerOf = (containerPath: string) => containerFiles.find((file) => dirname(file) === containerPath) ?? containerPath;
                  const [{ machine }, { NewerToolsError, SwiftPackage }, { bench }] = yield* Effect.all([Effect.promise(() => import('node:os')), Effect.promise(() => import('#/swift-package')), Effect.promise(() => import('#/executors/bench/executor'))], { concurrency: 'unbounded' });
                  const [reader, bundledGlob] = yield* Effect.all([SwiftPackage.open({ workspaceRoot, manifests, cacheRoot }), glob(['**/{Info.plist,*.entitlements}'])], { concurrency: 'unbounded' });
                  const scratchOf = SwiftPackage.scratch(cacheRoot);
                  const runTarget = (technology: ProjectPart['technology'], verb: string, target: TargetConfiguration): TargetRow => ({ verb, technology, ...((verb === 'test' || verb === 'test-host') && { toolchain: SwiftPackage.home }), target: { executor: executor('run'), cache: true, ...target } });
                  const iconography = yield* UndefinedOr.match(NxWorkspace.findManifest('@rasm/iconography/platforms/apple.node', import.meta.url), {
                      onUndefined: () => Effect.succeed(Array.empty<string>()),
                      onDefined: (manifest) =>
                          fs.realPath(dirname(manifest)).pipe(
                              Effect.map((real) => [relativize(real)].filter(NxWorkspace.isWorkspacePath)),
                              Effect.orElseSucceed(Array.empty<string>),
                          ),
                  });
                  const iconographyInputs = iconography.flatMap((at) => [
                      { input: context.input(at), projects: [context.readProjectName(at)] },
                      { input: context.input(at), projects: [context.readProjectName(at)], dependencies: true as const },
                  ]);
                  const xcodeCache = join(cacheRoot, 'xcode');
                  const derivedData = join(xcodeCache, 'DerivedData');
                  const sourcePackages = join(xcodeCache, 'SourcePackages');
                  const exclusive = ['lockf', '-kn', '.'] as const;
                  const bundled = bundledGlob[0] ?? [];
                  const idleReport = { containers: Array.empty<AnalyzedContainer>(), failures: Record.empty<string, string>() };
                  const xcodeReport = yield* Array.isReadonlyArrayEmpty(containerFiles)
                      ? Effect.succeed({ report: idleReport, missing: Option.none<string>() })
                      : Option.match(reader.developer, { onNone: () => Effect.succeed(false), onSome: (dev) => fs.exists(join(dev, 'usr', 'bin', 'xcodebuild')) }).pipe(
                            Effect.filterOrFail(Function.identity, () => new Cause.NoSuchElementError('xcodebuild absent')),
                            Effect.andThen(XcodeProject.analyze(workspaceRoot, containerFiles)),
                            Effect.map((report) => ({ report, missing: Option.none<string>() })),
                            Effect.catchIf(Cause.isNoSuchElementError, ({ message }) => Effect.succeed({ report: idleReport, missing: Option.some(`no Xcode target from ${containerFiles.join(', ')}: ${message}`) })),
                        );
                  const xcconfigLayers = yield* context.env('XCODE_XCCONFIG_FILE').pipe(
                      Option.toArray,
                      Effect.forEach((at) => Xcconfig.layers(workspaceRoot, resolve(workspaceRoot, at))),
                  );
                  const [xcconfigOverride, xcconfigInstalled] = Array.partition(xcconfigLayers.flat(), ({ path }) => Result.liftPredicate(relativize(path), NxWorkspace.isWorkspacePath, () => path));
                  const xcodeCacheable = Array.isReadonlyArrayEmpty(xcconfigInstalled);
                  const analyzedContainers = xcodeReport.report.containers.map((container) => {
                      const { path, schemes } = container;
                      const isWs = extname(path) === '.xcworkspace';
                      const packaging = Array.dedupe(schemes.filter((s) => isWs && s.containers.some(isPackagePath)).map(Struct.get('name')));
                      const ownerWorkspaces = xcodeReport.report.containers.filter((e) => extname(e.path) === '.xcworkspace' && e.projects.includes(path));
                      const root = isWs ? path : dirname(path);
                      const documents = container.buildFiles.filter((at) => NxWorkspace.isContained(at) && extname(at) === '.icon');
                      return {
                          ...container,
                          inputs: [...container.inputs, ...xcconfigOverride],
                          schemes: schemes.filter((s) => s.containers.length > 0),
                          packages: schemes
                              .flatMap(Struct.get('containers'))
                              .filter(isPackagePath)
                              .map((at) => resolve(workspaceRoot, at)),
                          file: markerOf(path),
                          root,
                          documents,
                          masters: Array.isReadonlyArrayNonEmpty(documents) ? [join(root, 'icons')] : [],
                          name: Predicate.isTupleOf(packaging, 1) ? packaging[0] : basename(path, extname(path)),
                          built: Predicate.isTupleOf(ownerWorkspaces, 1) ? ownerWorkspaces[0].path : path,
                      };
                  });
                  const builtPaths = Array.dedupe(analyzedContainers.flatMap(Struct.get('buildFiles'))).filter(NxWorkspace.isWorkspacePath);
                  const nativeGlobs = builtPaths.map((at) => join(escapeGlob(at), `**/*{${[...C_FAMILY_EXTENSIONS].join(',')}}`));
                  const nativeFiles = yield* nativeGlobs.length > 0 ? glob(nativeGlobs) : Effect.succeed(Array.empty<readonly string[]>());
                  const nativeInputs = new Set(builtPaths.filter((at, index) => C_FAMILY_EXTENSIONS.has(extname(at)) || (nativeFiles[index]?.length ?? 0) > 0));
                  const xcodeFailures = Record.toEntries(xcodeReport.report.failures).map(([containerPath, reason]) => [markerOf(containerPath), new Cause.UnknownError(containerPath, reason)] as const);
                  const packageEntries = Array.isReadonlyArrayEmpty(reader.installed)
                      ? []
                      : yield* Effect.forEach(
                            manifests,
                            (file) =>
                                Effect.gen(function* () {
                                    const described = yield* reader.read(file);
                                    const packageManifest = Array.fromNullishOr(NxWorkspace.findManifest(pathToFileURL(join(workspaceRoot, file)).href))
                                        .map(relativize)
                                        .filter(NxWorkspace.isContained);
                                    const files = yield* Effect.forEach(packageManifest, (at) => NxWorkspace.decodeFile(PackageFiles, at, { root: workspaceRoot }).pipe(Effect.map(({ files: entries }) => entries.map((entry) => posix.join(posix.dirname(at), entry)))));
                                    return { file, ...described, files: files.flat(), packageManifest };
                                }).pipe(
                                    Effect.result,
                                    Effect.map((entry) => [file, entry] as const),
                                ),
                            { concurrency: 'unbounded' },
                        );
                  const [describedPackages, failedPackages] = Array.partition(packageEntries, ([file, result]) =>
                      Result.match(result, { onFailure: (error) => Result.fail([file, error] as const), onSuccess: (entry) => Result.succeed(describePackage({ ...entry, bundled, builder: analyzedContainers.findLast(({ packages }) => packages.includes(resolve(workspaceRoot, dirname(file)))), options })) }),
                  );
                  const newerTools = Schema.is(NewerToolsError);
                  const [newerManifests, packageFailures] = Array.partition(failedPackages, ([file, error]) => (newerTools(error) ? Result.succeed([file, error.message] as const) : Result.fail([file, error] as const)));
                  const moduleTargets = describedPackages.flatMap(Struct.get('targets'));
                  const nativePaths = Array.dedupe(moduleTargets.filter(({ moduleType }) => isNativeTarget(moduleType)).map(Struct.get('at')));
                  const realNativePaths = new Map(
                      yield* Effect.forEach(
                          nativePaths,
                          (at) =>
                              fs.realPath(join(workspaceRoot, at)).pipe(
                                  Effect.map(relativize),
                                  Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(at)),
                                  Effect.map((real) => [at, NxWorkspace.isWorkspacePath(real) ? real : at] as const),
                              ),
                          { concurrency: 'unbounded' },
                      ),
                  );
                  const nativeRootOf = (at: string) => realNativePaths.get(at) ?? at;
                  const cmakeMarkers = Array.dedupe([...realNativePaths.values()]).map((at) => escapeGlob(join(at, 'CMakeLists.txt')));
                  const cmakeRoots = new Set((yield* cmakeMarkers.length > 0 ? glob(cmakeMarkers) : Effect.succeed(Array.empty<readonly string[]>())).flat().map((file) => dirname(file)));
                  const ownedNativeTargets = Array.groupBy(
                      moduleTargets.filter(({ moduleType }) => isNativeTarget(moduleType)),
                      ({ at }) => nativeRootOf(at),
                  );
                  const nativeOwner = (real: string) => ownedNativeTargets[real]?.find(({ at }) => at === real) ?? ownedNativeTargets[real]?.[0];
                  const rootOf = (node: PackageGraphNode) => {
                      const real = 'moduleType' in node && isNativeTarget(node.moduleType) ? nativeRootOf(node.at) : undefined;
                      return UndefinedOr.match(real, { onUndefined: () => node.root, onDefined: (at) => (cmakeRoots.has(at) ? at : (nativeOwner(at)?.root ?? node.root)) });
                  };
                  const ownsNativeCheck = (target: (typeof moduleTargets)[number]) => !isNativeTarget(target.moduleType) || (!cmakeRoots.has(nativeRootOf(target.at)) && nativeOwner(nativeRootOf(target.at)) === target);
                  const clangHeaderRoots = Array.dedupe(moduleTargets.filter(ownsNativeCheck).flatMap(({ headerRoot }) => Array.fromNullishOr(headerRoot).map(nativeRootOf)));
                  const clangHeaderGlobs = clangHeaderRoots.map((dir) => join(escapeGlob(dir), CLANG_HEADER_GLOB));
                  const clangHeadersByRoot = new Map(Array.zip(clangHeaderRoots, clangHeaderGlobs.length > 0 ? yield* glob(clangHeaderGlobs) : []));
                  const required = yield* Config.withDefault(Config.Boolean('NX_SWIFT_REQUIRE_PROJECT_GRAPH'), false);
                  const unavailable = [
                      ...(Array.isReadonlyArrayEmpty(reader.installed) ? manifests.slice(0, 1).map((file) => [file, `no project from ${manifests.join(', ')}: no Swift toolchain`] as const) : []),
                      ...Option.toArray(xcodeReport.missing).flatMap((warning) => containerFiles.slice(0, 1).map((file) => [file, warning] as const)),
                      ...newerManifests,
                  ];
                  const warningsByFile = Array.groupBy(
                      [
                          ...unavailable,
                          ...Array.cartesian(
                              describedPackages.flatMap(({ file, targets }) => targets.map(({ at }) => ({ file, at }))),
                              manifests,
                          )
                              .filter(([{ file, at }, inner]) => inner !== file && NxWorkspace.ancestors(inner).includes(at))
                              .map(([{ file }, inner]) => [file, `${inner}: compiled into a target of ${file}, exclude or move it`] as const),
                      ],
                      ([file]) => file,
                  );
                  const warningsFor = (file: string) => (warningsByFile[file] ?? []).map(([, message]) => message);
                  const packagesByDir = new Map(describedPackages.map((local) => [resolve(workspaceRoot, local.folder), local] as const));
                  const links = describedPackages.flatMap((local) => {
                      const localDeps = local.locals.flatMap(({ key, path }) => Array.fromNullishOr(packagesByDir.get(path)).map((owner) => ({ key, owner })));
                      const matchedUses = Array.cartesian(
                          local.targets.flatMap((from) => from.uses.map((use) => ({ from, ...use }))),
                          localDeps,
                      ).filter(([{ owner }, { key }]) => owner === null || owner.toLowerCase() === key);
                      const linkedOwners = new Set(matchedUses.map(([, { owner }]) => owner));
                      return [
                          ...localDeps.filter(({ owner }) => !linkedOwners.has(owner)).map(({ owner }) => ({ file: local.file, from: local, to: owner, type: DependencyType.static as const, sourceFile: local.file })),
                          ...local.targets.flatMap((from) => local.targets.filter(({ name }) => from.builds.includes(name)).map((to) => ({ file: local.file, from, to, type: DependencyType.implicit as const }))),
                          ...matchedUses.flatMap(([{ from, used }, { owner }]) => findProductTargets(owner, [used]).map((to) => ({ file: local.file, from, to, type: DependencyType.implicit as const }))),
                      ];
                  });
                  const { reach } = Reach<PackageGraphNode>(
                      [...describedPackages, ...moduleTargets],
                      links.map(({ from, to }) => [from, to] as const),
                  );
                  const ownedEdges = describedPackages.flatMap((local) => local.targets.filter(({ root }) => root !== local.root).map((to) => ({ file: local.file, from: local, to, type: DependencyType.implicit as const })));
                  const edgesByFile = new Map(
                      Record.toEntries(Array.groupBy([...links, ...ownedEdges], Struct.get('file'))).map(([file, rows]) => [
                          file,
                          Array.dedupeWith(
                              rows.map((row): RawProjectGraphDependency => ({ ...Struct.omit(row, ['from', 'to', 'file']), source: rootOf(row.from), target: rootOf(row.to) })).filter(({ source, target }) => source !== target),
                              (a, b) => a.source === b.source && a.target === b.target,
                          ),
                      ]),
                  );
                  const inputsOf = (node: PackageGraphNode) => {
                      const real = 'at' in node && realNativePaths.has(node.at) ? nativeRootOf(node.at) : undefined;
                      return [...node.inputs, ...(real !== undefined && 'at' in node && real !== node.at ? [NxWorkspace.fileset(real, '**/*'), `!${NxWorkspace.fileset(real, '**/*.md')}`] : [])];
                  };
                  const packageAt = (at: string) => Array.fromNullishOr(packagesByDir.get(resolve(workspaceRoot, at)));
                  const packageClosure = (roots: readonly DescribedPackage[]) => Reach.from(roots, (local) => local.locals.flatMap(({ path }) => Array.fromNullishOr(packagesByDir.get(path))));
                  const buildMembers = (local: DescribedPackage, products?: readonly string[]) => reach([local, ...linkedTargets(local, products).filter(({ type }) => type !== 'test')]);
                  const nativeProjects = new Map(analyzedContainers.filter(({ path }) => !isPackagePath(path)).map((c) => [c.path, c] as const));
                  const nativeClosure = (paths: readonly string[]) =>
                      Reach.from(
                          paths.flatMap((at) => Array.fromNullishOr(nativeProjects.get(at))),
                          (c) => c.projects.flatMap((at) => Array.fromNullishOr(nativeProjects.get(at))),
                      );

                  const appRoots = new Set(analyzedContainers.filter(({ path }) => !isPackagePath(path)).map(Struct.get('root')));
                  const allParts: readonly ProjectPart[] = [
                      ...describedPackages.flatMap((local): readonly ProjectPart[] => {
                          const { file, folder, name, root, title, built, isBenchmarkPackage, platforms, products, published, targets, requirements } = local;
                          const scratch = scratchOf(folder);
                          const debugProducts = SwiftPackage.products(scratch, 'Debug');
                          const releaseProducts = SwiftPackage.products(scratch, 'Release');
                          const shipped = products.filter((p) => published.some((e) => Glob.match(Glob.make(e), join(releaseProducts, p.name)))).map(Struct.get('name'));
                          const buildTarget = targetName('build');
                          const closure = packageClosure([local]);
                          const hasRemote = closure.some((pkg) => pkg.hasRemoteDependencies);
                          const localOwners = Array.dedupe(closure.map(Struct.get('name'))).filter((owner) => owner !== name);
                          const resolvedLock = hasRemote ? [NxWorkspace.fileset(folder, 'Package.resolved')] : [];
                          const buildInputs = [...buildMembers(local).flatMap(inputsOf), ...resolvedLock];
                          const testInputs = [...reach([local, ...targets]).flatMap(inputsOf), ...resolvedLock];
                          const releaseDefault = Array.isReadonlyArrayNonEmpty(shipped) || products.some(({ type }) => type.library?.[0] === 'dynamic');
                          const emitting = products.filter(({ targets: members }) => !members.every((member) => targets.some(({ name: held, moduleType }) => held === member && moduleType === 'SystemLibraryTarget')));
                          const portable = Array.isReadonlyArrayNonEmpty(emitting) && emitting.every(({ binary }) => binary !== undefined) && NxWorkspace.isWorkspacePath(scratch);
                          const listOutputs = (bin: string) =>
                              portable ? [...products.flatMap(({ binary }) => Array.fromNullishOr(binary)).flatMap((at) => [NxWorkspace.fileset(join(bin, at)), NxWorkspace.fileset(join(bin, `${at}.dSYM`))]), ...['*.bundle', '*.framework'].map((bundle) => NxWorkspace.fileset(bin, bundle))] : [];
                          const scratches = Array.dedupe([scratch, ...(isBenchmarkPackage ? Record.values(bench.modes).map(({ traits }) => SwiftPackage.traited(scratch, traits).scratch) : [])]);
                          const sweep = (action: 'clean' | 'reset') => scratches.map((at) => ({ command: ['swift', 'package', '--package-path', folder, '--scratch-path', at, action], when: ['test', '-d', at] }) as const);
                          const pin = (at: string, ...flags: readonly string[]) =>
                              ['--package-path', folder, '--scratch-path', at, ...flags, ...(hasRemote ? ['--force-resolved-versions'] : []), SwiftPackage.caching, '--explicit-target-dependency-import-check', 'error', '--no-color-diagnostics', '--disable-index-store'] as const;
                          const buildCmd = ['swift', 'build', ...pin(scratch)] as const;
                          const releaseCmd = [...buildCmd, '--configuration', 'release'] as const;
                          const macosFlag = Array.match(platforms.filter((e) => e.name.toLowerCase() === 'macos').map(Struct.get('version')), { onEmpty: Array.empty<string>, onNonEmpty: (vs) => [`-mmacosx-version-min=${Array.max(vs, (a, b) => Order.Number(a.localeCompare(b, undefined, { numeric: true }), 0))}`] });
                          const packageTargets: readonly TargetRow[] = [
                              ...(built || isBenchmarkPackage
                                  ? []
                                  : [
                                        runTarget('swift', 'build', {
                                            ...compilation,
                                            cache: portable,
                                            inputs: buildInputs,
                                            options: { runs: [buildCmd], outputs: listOutputs(debugProducts) },
                                            configurations: { debug: { runs: [buildCmd], outputs: listOutputs(debugProducts) }, release: { runs: [releaseCmd], outputs: listOutputs(releaseProducts) } },
                                            ...(releaseDefault && { defaultConfiguration: 'release' }),
                                            metadata: { description: `Builds ${title}${releaseDefault ? ' in release by default' : ''}${portable ? ', caching its product files' : ''}`, help: Plugin.help('swift build --help', '--product', products[0]?.name ?? title) },
                                        }),
                                        ...(analyzedContainers.some((c) => c.root === root)
                                            ? []
                                            : [
                                                  runTarget('swift', 'check', {
                                                      ...compilation,
                                                      inputs: buildInputs,
                                                      ...(portable ? { dependsOn: [buildTarget], options: { runs: [] } } : { options: { runs: [releaseDefault ? releaseCmd : buildCmd] } }),
                                                      metadata: { description: `Checks ${title} by building its SwiftPM targets` },
                                                  }),
                                              ]),
                                        ...Array.fromNullishOr(targets.find(({ type, host }) => type === 'test' && host === undefined)).map(({ name: tested }) =>
                                            runTarget('swift', 'test', {
                                                ...compilation,
                                                inputs: testInputs,
                                                options: { runs: [['swift', 'test', '--parallel', ...pin(scratch), ...targets.flatMap(({ name: hostedName, host }) => (host === undefined ? [] : ['--skip', `^${RegExp.escape(hostedName)}\\.`]))]] },
                                                metadata: { help: Plugin.help('swift test --help', '--filter', tested) },
                                            }),
                                        ),
                                    ]),
                              upgrade({
                                  technology: 'swift',
                                  inputs: testInputs,
                                  ...(localOwners.length > 0 && { dependsOn: [{ projects: localOwners, target: targetName('upgrade'), params: 'forward' as const }] }),
                                  options: { commands: [{ executor: executor('upgrade'), options: { packages: [folder], requirements } }] },
                                  description: `Moves the remote requirements of ${title} to the newest releases their ranges allow and updates Package.resolved`,
                                  help: 'swift package update --help',
                              }),
                          ];
                          const packageClean: CleanContribution = {
                              commands: sweep('clean'),
                              cacheCommands: sweep('reset'),
                              metadata: { description: `Removes the build artifacts of each build folder of ${title}, trait builds included, and under configuration cache each whole build folder, dependency checkouts included`, help: Plugin.help('swift package clean --help') },
                          };
                          const tidyTargets = (target: DescribedPackage['targets'][number]): readonly TargetRow[] => {
                              const reached = reach([target]);
                              const reachedHeaders = Array.dedupe(reached.flatMap((n) => ('headers' in n ? n.headers : [])));
                              const sources = Array.groupBy(
                                  target.sources.map((s) => join(target.at, s)),
                                  extname,
                              );
                              const [cxxHeaders, cHeaders] = Array.partition(UndefinedOr.match(target.headerRoot, { onUndefined: Array.empty<string>, onDefined: (dir) => clangHeadersByRoot.get(nativeRootOf(dir)) ?? [] }), (h) => (CXX_HEADERS.includes(extname(h)) ? Result.succeed(h) : Result.fail(h)));
                              const headerFilter = `--header-filter=(^|/)${RegExp.escape(target.at)}/`;
                              const invocations = [
                                  ...C_FAMILY_SOURCES.map(({ extensions, language, flags }) => ({ files: extensions.flatMap((ext) => sources[ext] ?? []), filter: language === 'cxx' ? [headerFilter] : [], flags: [...flags, ...reachedHeaders, ...target.compilerFlags[language]] })),
                                  { files: cHeaders, filter: [], flags: ['-x', 'c-header', ...reachedHeaders, ...target.compilerFlags.c] },
                                  { files: cxxHeaders, filter: [headerFilter], flags: ['-x', 'c++-header', ...reachedHeaders, ...target.compilerFlags.cxx] },
                              ].filter(({ files }) => files.length > 0);
                              const lint = (...extra: readonly string[]) =>
                                  invocations.map(({ files, filter, flags }): Array.NonEmptyReadonlyArray<string> => ['clang-tidy', '--experimental-custom-checks', '--allow-enabling-analyzer-alpha-checkers', '--checks=custom-*', '--quiet', ...filter, ...extra, ...files, '--', ...flags, ...macosFlag]);
                              return invocations.length === 0
                                  ? []
                                  : [
                                        runTarget('swift', 'check', {
                                            inputs: [
                                                ...reached.flatMap(inputsOf),
                                                ...Array.dedupe([target.at, ...Array.fromNullishOr(target.headerRoot).map(nativeRootOf)].flatMap(NxWorkspace.ancestorsOrSelf)).map((at) => NxWorkspace.fileset(at, '.clang-tidy')),
                                                { runtime: 'clang-tidy --version' },
                                                { runtime: 'xcrun --sdk macosx --show-sdk-build-version' },
                                                { runtime: 'xcrun --sdk macosx clang --version | head -n 1' },
                                            ],
                                            options: { sdk: 'macosx', runs: [], checks: lint() },
                                        }),
                                        { verb: 'fix', technology: 'swift', target: { executor: executor('run'), options: { sdk: 'macosx', runs: lint('--fix', '--warnings-as-errors=-*') } } },
                                    ];
                          };
                          const mainTarget = targets.find((t) => t.name === title);
                          const modules = isBenchmarkPackage ? [] : targets.filter((t) => t.type !== 'test' && t.name !== title && ownsNativeCheck(t)).map((t) => ({ name: t.name, root: t.at, target: t, rows: tidyTargets(t), clean: undefined }));
                          const hosted = (built ? [] : targets).flatMap((member): readonly ProjectPart[] => {
                              const { name: hostedName, at, host } = member;
                              return host === undefined
                                  ? []
                                  : [
                                        {
                                            file,
                                            name: hostedName,
                                            root: at,
                                            technology: 'swift',
                                            hosted: { host, deps: [root] },
                                            targets: [
                                                runTarget('swift', 'test-host', {
                                                    cache: false,
                                                    parallelism: false,
                                                    ...compilation,
                                                    inputs: testInputs,
                                                    options: { runs: [['swift', 'test', ...pin(scratch), '--filter', `^${RegExp.escape(hostedName)}\\.`]] },
                                                    metadata: { description: `Runs ${host} host tests of ${hostedName} through ${title}`, help: Plugin.help('swift test --help', '--verbose') },
                                                }),
                                            ],
                                        },
                                    ];
                          });
                          const suites = (built ? [] : targets).flatMap((target): readonly ProjectPart[] =>
                              UndefinedOr.match(target.bench, {
                                  onUndefined: () => [],
                                  onDefined: ({ gated, linked }) => {
                                      const suiteInputs = Array.dedupe([...reach([target]).flatMap(inputsOf), ...resolvedLock]);
                                      const traited = SwiftPackage.traited(scratch, bench.modes.timed.traits);
                                      const outputDir = UndefinedOr.map(options.outputPath, (tpl) => resolveOutput(tpl, target.at, target.name));
                                      const benchRow: TargetRow = gated
                                          ? Plugin.bench(context, {
                                                technology: 'swift',
                                                weight: context.cores,
                                                toolchain: SwiftPackage.home,
                                                inputs: suiteInputs,
                                                options: { packagePath: folder, target: target.name, ...(outputDir !== undefined && { outputDir }) },
                                                configurations: { stacks: { mode: 'stacks' } },
                                                description: `Runs Release benchmark target ${target.name} of ${title} via ordo-one/benchmark, comparing it with the merge base`,
                                                help: 'swift package benchmark --help',
                                            })
                                          : {
                                                verb: 'bench',
                                                technology: 'swift',
                                                toolchain: SwiftPackage.home,
                                                target: {
                                                    executor: executor('bench'),
                                                    parallelism: false,
                                                    ...compilation,
                                                    inputs: suiteInputs,
                                                    options: { packagePath: folder, mode: 'executable', executable: target.name, ...(outputDir !== undefined && { outputDir }) },
                                                    metadata: { description: `Runs companion executable ${target.name} of ${title} in release`, help: Plugin.help('swift run --help') },
                                                },
                                            };
                                      return [
                                          {
                                              file,
                                              name: target.name,
                                              root: target.at,
                                              technology: 'swift',
                                              bench: { host: links.some(({ from, to }) => from === target && 'shaders' in to && to.shaders) ? METAL_HOST : linked },
                                              targets: [
                                                  runTarget('swift', 'build', {
                                                      ...compilation,
                                                      cache: false,
                                                      inputs: suiteInputs,
                                                      options: { runs: [['swift', 'build', ...pin(traited.scratch, ...traited.flags), '--configuration', 'release', '--product', target.name]] },
                                                      metadata: { description: `Builds benchmark target ${target.name} of ${title} in release`, help: Plugin.help('swift build --help', '--jobs', '4') },
                                                  }),
                                                  benchRow,
                                              ],
                                          },
                                      ];
                                  },
                              }),
                          );
                          const benchHosts = Array.dedupe(suites.map((part) => part.bench?.host));
                          const packageHost = Predicate.isTupleOf(benchHosts, 1) ? benchHosts[0] : undefined;
                          return [
                              ...[{ name, root, target: mainTarget, rows: [...packageTargets, ...Array.fromNullishOr(mainTarget).filter(ownsNativeCheck).flatMap(tidyTargets)], clean: packageClean }, ...modules].map(({ target, rows, clean, ...part }): ProjectPart => {
                                  const shared = { file, name: part.name, root: part.root, technology: 'swift' as const, clean, ...(part.root === root && packageHost !== undefined && { host: packageHost }) };
                                  return UndefinedOr.match(target?.product, {
                                      onUndefined: () => ({ ...shared, targets: rows }),
                                      onDefined: (product) => {
                                          const productInputs = [...buildMembers(local, [product]).flatMap(inputsOf), ...resolvedLock];
                                          const signed = { run: [...releaseCmd, '--product', product], sign: ['codesign', '--force', '--options', 'runtime', ...(target?.entitlements ?? []).flatMap((at) => ['--entitlements', at])] };
                                          const installRows: readonly TargetRow[] = shipped.includes(product)
                                              ? []
                                              : [
                                                    {
                                                        verb: 'install',
                                                        technology: 'swift',
                                                        target: { executor: executor('install'), weight: context.cores, inputs: productInputs, options: { products: [{ ...signed, product, executable: join(releaseProducts, product) }] }, metadata: { help: Plugin.help('swift build --help', '--jobs', '4') } },
                                                    },
                                                ];
                                          return UndefinedOr.match(target?.plist, {
                                              onUndefined: () => ({ ...shared, targets: [...rows, ...installRows] }),
                                              onDefined: (plist) => {
                                                  const productDir = options.outputPath === undefined ? releaseProducts : join(resolveOutput(options.outputPath, part.root, part.name), 'products', product);
                                                  const packOutput = NxWorkspace.fileset(join(productDir, `${product}.zip`));
                                                  const packRow: TargetRow = {
                                                      verb: 'pack',
                                                      release: true,
                                                      technology: 'swift',
                                                      target: {
                                                          executor: executor('pack'),
                                                          weight: context.cores,
                                                          cache: true,
                                                          inputs: [NxWorkspace.fileset(plist), ...productInputs, { env: 'ASC_API_KEY_ID' }],
                                                          options: { products: [{ ...signed, executable: join(releaseProducts, product), folder: productDir }], outputs: [packOutput] },
                                                          configurations: { release: { release: true, outputs: [packOutput] } },
                                                          metadata: { help: Plugin.help('man ditto', '--norsrc') },
                                                      },
                                                  };
                                                  return { ...shared, manifest: relative(part.root, plist), targets: [...rows, ...installRows, packRow] };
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
                          const { path, schemes, file, root, name, built, documents, masters } = container;
                          const resolvedOutput = UndefinedOr.map(options.outputPath, (at) => resolveOutput(at, root, name));
                          const buildTarget = targetName('build');
                          const packTarget = targetName('pack');
                          const upgradeTarget = targetName('upgrade');
                          const codegenTarget = targetName('codegen');
                          const isWorkspace = extname(built) === '.xcworkspace';
                          const released = extname(path) === '.xcodeproj';
                          const lead = built === path ? Array.head(schemes) : Option.none<AnalyzedScheme>();
                          const lock = join(built, isWorkspace ? '' : 'project.xcworkspace', 'xcshareddata', 'swiftpm', 'Package.resolved');
                          const flags = [isWorkspace ? '-workspace' : '-project', built, '-skipMacroValidation', '-skipPackagePluginValidation'] as const;
                          const cacheFlags = ['-derivedDataPath', derivedData, '-clonedSourcePackagesDirPath', sourcePackages] as const;
                          const destination = ['-destination', `platform=macOS,arch=${machine()},variant=macos`] as const;
                          const generic = ['-destination', 'generic/platform=macOS'] as const;
                          const invoke = (action: string, scheme: string, ...extra: readonly string[]): Array.NonEmptyReadonlyArray<string> => [
                              ...exclusive,
                              'xcodebuild',
                              action,
                              ...flags,
                              ...cacheFlags,
                              '-onlyUsePackageVersionsFromResolvedFile',
                              '-IDEBuildingContinueBuildingAfterErrors=YES',
                              '-scheme',
                              scheme,
                              ...extra,
                          ];
                          const productsOf = (scheme: string, variant: readonly string[]) => join(xcodeCache, 'Products', `${[scheme, ...variant].join('-')}.xctestproducts`);
                          const invocationsOf = (configuration: string) => join(derivedData, 'Logs', `${configuration}.log`);
                          const configurationOf = (action: keyof AnalyzedScheme['configurations']) => schemes[0]?.configurations[action] ?? 'Debug';
                          const scopeOf = (action: keyof AnalyzedScheme['actions'], selected: readonly AnalyzedScheme[] = schemes) => {
                              const entries = selected.flatMap(({ actions }) => actions[action]);
                              const projects = nativeClosure([...entries.map(Struct.get('container')), ...(released ? [path] : [])]);
                              const direct = entries.flatMap(({ container: at, target }) =>
                                  packageAt(at).flatMap((local) => [
                                      local,
                                      ...Array.union(
                                          local.targets.filter((m) => m.name === target),
                                          findProductTargets(local, [target]),
                                      ),
                                  ]),
                              );
                              const linked = projects.flatMap(({ products }) => Record.collect(products, (at, names) => packageAt(at).flatMap((local) => [local, ...findProductTargets(local, names)]))).flat();
                              return { projects, packageMembers: reach(Array.dedupe([...direct, ...linked])), schemeFiles: selected.map(Struct.get('file')), buildFiles: projects.flatMap(Struct.get('buildFiles')), scriptFiles: projects.flatMap(Struct.get('scriptFiles')) };
                          };
                          const buildScope = scopeOf('build');
                          const checkScope = scopeOf('analyze');
                          const testScope = scopeOf('test', schemes.filter(Struct.get('tests')));
                          const archiveScope = scopeOf(
                              'archive',
                              schemes.filter(({ archive }) => archive !== undefined),
                          );
                          const packages = Array.dedupe([buildScope, checkScope, testScope, archiveScope].flatMap(Struct.get('packageMembers'))).filter((m): m is DescribedPackage => !('type' in m));
                          const seed = packages.map(({ folder }) => join(folder, 'Package.resolved')).at(0);
                          const configured = Record.fromIterableWith(container.configurations, (c) => [c, ['-configuration', c]] as const);
                          const launches = Array.dedupe(schemes.flatMap(({ launch }) => Array.fromNullishOr(launch)));
                          const launched = Predicate.isTupleOf(launches, 1) ? { defaultConfiguration: launches[0].toLowerCase() } : {};
                          const hasNativeAnalysis = checkScope.buildFiles.some((at) => nativeInputs.has(at)) || (!released && checkScope.packageMembers.some((m) => 'moduleType' in m && m.moduleType === 'ClangTarget'));
                          const swiftModules =
                              options.swiftlint === undefined
                                  ? []
                                  : checkScope.packageMembers.flatMap((member) => ('moduleType' in member && member.moduleType === 'SwiftTarget' ? [{ member, sources: member.sources.filter((at) => extname(at) === '.swift').map((at) => join(member.at, at)) }] : [])).filter(({ sources }) => sources.length > 0);
                          const appSources = released && options.swiftlint !== undefined ? Array.dedupe([...checkScope.buildFiles.filter((at) => extname(at) === '.swift' && NxWorkspace.isContained(at)), ...swiftModules.filter(({ member }) => member.at === root).flatMap(Struct.get('sources'))]) : [];
                          const linted = released ? [] : swiftModules.filter(({ member }) => !appRoots.has(member.at));
                          const installable = schemes.flatMap(({ name: scheme, archive, launch }) =>
                              Array.fromNullishOr(archive).map(({ configuration, feed }) => {
                                  const install = (selected: string, ...target: readonly string[]) => ({ run: invoke('install', scheme, ...target, '-configuration', selected), ...(resolvedOutput !== undefined && { folder: join(resolvedOutput, 'installation', scheme, selected) }) });
                                  return { scheme, configuration, feed, installed: install(configuration, ...generic), launched: Array.fromNullishOr(launch).map((selected) => ({ configuration: selected, installed: install(selected, ...destination) })) };
                              }),
                          );
                          const archived = Array.cartesianWith(Array.fromNullishOr(resolvedOutput), installable, (at, { scheme, configuration, feed }) => {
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
                              };
                          });
                          const debugged = Array.groupBy(installable.flatMap(Struct.get('launched')), ({ configuration }) => configuration.toLowerCase());
                          const tests = schemes
                              .filter(Struct.get('tests'))
                              .flatMap(({ name: scheme, plans, testables }) => Array.match(plans, { onEmpty: () => [{ default: true, scheme, plan: Array.empty<string>(), entries: testables }], onNonEmpty: Array.map((p) => ({ default: p.default, scheme, plan: [p.name], entries: p.entries })) }))
                              .map(({ default: selected, scheme, plan, entries }) => {
                                  const hosted = entries.flatMap(({ container: at, target }) => packageAt(at).flatMap(({ targets }) => targets.filter(({ name: held, host }) => held === target && host !== undefined)));
                                  return { default: selected, scheme, plan, bundle: [scheme, ...plan], hosted, portable: hosted.length < entries.length, selection: Array.empty<string>() };
                              });
                          const portable = (rows: readonly (typeof tests)[number][]) => rows.flatMap((row) => (row.portable ? [{ ...row, selection: row.hosted.map((member) => `-skip-testing:${member.name}`) }] : []));
                          const [defaults, others] = Array.partition(tests, (row) => (row.default ? Result.succeed(row) : Result.fail(row)));
                          const builds = schemes.map(({ name: scheme }) => invoke('build', scheme, ...destination));
                          const plans = Record.filter(
                              Record.map(
                                  Array.groupBy(others, ({ plan }) => plan.join('').toLowerCase()),
                                  portable,
                              ),
                              Array.isReadonlyArrayNonEmpty,
                          );
                          const portableDefaults = Array.match(portable(defaults), { onNonEmpty: Function.identity, onEmpty: () => Record.values(plans).flat() });
                          const buildTests = (scheme: string, added: readonly string[] = [], ...variant: readonly string[]) => invoke('build-for-testing', scheme, ...destination, '-testProductsPath', productsOf(scheme, variant), ...added);
                          const runTests = (rows: readonly (typeof tests)[number][], ...variant: readonly string[]) => ({
                              checks: rows.map(({ scheme, plan, selection }): Array.NonEmptyReadonlyArray<string> => [...exclusive, 'xcodebuild', 'test-without-building', ...destination, '-testProductsPath', productsOf(scheme, variant), ...plan.flatMap((p) => ['-testPlan', p]), ...selection]),
                              ...(resolvedOutput !== undefined && { results: rows.map(({ bundle }) => join(resolvedOutput, 'results', `${[...bundle, ...variant].join('-')}.xcresult`)), stage: join(xcodeCache, 'Results') }),
                          });
                          const configureTests = (rows: readonly (typeof tests)[number][], added: readonly string[] = [], ...variant: readonly string[]) => ({
                              ...runTests(rows, ...variant),
                              runs: Array.dedupe(rows.map(Struct.get('scheme'))).map((scheme) => buildTests(scheme, added, ...variant)),
                              ...(variant.every((held) => !(held in SANITIZERS)) && { log: invocationsOf(variant[0] ?? configurationOf('test')) }),
                          });
                          const basePaths = [file, markerOf(built), ...container.inputs, lock, ...Array.fromNullishOr(seed)];
                          const buildFiles = Array.dedupe([buildScope, checkScope, testScope, archiveScope].flatMap((scope) => [...scope.buildFiles, ...scope.scriptFiles])).filter(NxWorkspace.isContained);
                          const actionInputs = (action: 'build' | 'archive' | 'test' | 'analyze', scopes: readonly ReturnType<typeof scopeOf>[]) => {
                              const projects = Array.dedupe(scopes.flatMap(Struct.get('projects')));
                              const files = [...basePaths, ...scopes.flatMap(Struct.get('schemeFiles')), ...projects.flatMap((p) => [p.file, ...p.inputs])];
                              return [
                                  ...Array.dedupe(projects.map(Struct.get('root'))).flatMap((f) => [NxWorkspace.fileset(f, '**/*'), `!${NxWorkspace.fileset(f, '**/*.md')}`, ...(action === 'test' ? [] : [`!${NxWorkspace.fileset(f, '**/*.xctestplan')}`])]),
                                  ...files.flatMap((at) => (NxWorkspace.isContained(at) && (action === 'test' || extname(at) !== '.xctestplan') ? [NxWorkspace.fileset(at)] : [])),
                                  ...scopes.flatMap(Struct.get('packageMembers')).flatMap(inputsOf),
                                  ...Array.dedupe(scopes.flatMap((scope) => [...scope.buildFiles, ...scope.scriptFiles]))
                                      .filter(NxWorkspace.isContained)
                                      .flatMap((at) => [escapeGlob(at), join(escapeGlob(at), '**/*')])
                                      .flatMap((o) => [join('{workspaceRoot}', o), { dependentTasksOutputFiles: o }]),
                                  { runtime: 'xcodebuild -version' },
                              ];
                          };
                          const buildInputs = actionInputs('build', [buildScope]);
                          const [testRead, hostRead] = Array.partition(tests, ({ portable: isPortable, hosted }) => (isPortable ? Result.succeed(hosted) : Result.fail(hosted)));
                          const unread = new Set<PackageGraphNode>(hostRead.flat()).difference(new Set<PackageGraphNode>(testRead.flat()));
                          const testInputs = actionInputs('test', [{ ...testScope, packageMembers: testScope.packageMembers.filter((member) => !unread.has(member)) }]);
                          const packInputs = actionInputs('archive', [archiveScope]);
                          const syncGenerators = schemes.some((s) => s.containers.every(isPackagePath)) ? [executor('package-schemes')] : undefined;
                          const xcodeRun = { ...compilation, cache: xcodeCacheable, ...(syncGenerators !== undefined && { syncGenerators }) };
                          const maxTestResults = Record.reduce(plans, portableDefaults.length, (max, { length }) => Math.max(max, length));
                          const otherPackageNames = Array.dedupe(packages.map(Struct.get('name'))).filter((n) => n !== name);
                          const feeds = Array.dedupe(archived.flatMap(({ feed }) => Array.fromNullishOr(feed)));
                          const codegen = masters.map((folder): TargetRow => ({
                              name: codegenTarget,
                              technology: 'xcode',
                              target: {
                                  executor: executor('codegen'),
                                  cache: true,
                                  inputs: [NxWorkspace.fileset(folder, '**/*'), ...iconographyInputs],
                                  outputs: documents.map((document) => NxWorkspace.fileset(document)),
                                  options: { documents, masters: folder },
                                  metadata: { description: 'Writes each Icon Composer document the project builds from the master in its icons folder' },
                              },
                          }));
                          const generating = masters.map(() => codegenTarget);
                          const compiling = [...(released ? [`^${buildTarget}`] : []), ...generating];
                          const sparklePublish: readonly TargetRow[] =
                              released && Array.isReadonlyArrayNonEmpty(feeds)
                                  ? [
                                        publish({
                                            technology: 'xcode',
                                            dependsOn: [packTarget],
                                            files: ['**/[!.]*.dmg'],
                                            options: {
                                                credentials: [...SPARKLE_CREDENTIALS],
                                                commands: Array.flatMap(feeds, (raw) => {
                                                    const url = new URL(raw);
                                                    const prefix = posix.dirname(url.pathname).replace(/^\/+/v, '');
                                                    const filename = posix.basename(url.pathname);
                                                    const outputArgs = filename === 'appcast.xml' ? [] : ['-o', `{args.scratch}/${filename}`];
                                                    return Array.make(
                                                        ['sh', '-c', 'rclone sync "${SPARKLE_REMOTE%/}/$1" "$2"', '_', prefix, '{args.scratch}'] as const,
                                                        ['sh', '-c', 'dest=$(basename "$1" .dmg) && cp "$1" "$2/${dest}-$3.dmg"', '_', '{args.file}', '{args.scratch}', '{args.version}'] as const,
                                                        ['sh', '-c', 'printenv SPARKLE_ED_PRIVATE_KEY | generate_appcast "$@"', '_', '--ed-key-file', '-', '--download-url-prefix', new URL('.', url).href, '--auto-prune-update-files', ...outputArgs, '{args.scratch}'] as const,
                                                        ['sh', '-c', 'rclone sync "$1" "${SPARKLE_REMOTE%/}/$2"', '_', '{args.scratch}', prefix] as const,
                                                    );
                                                }),
                                            },
                                            help: 'generate_appcast --help',
                                        }),
                                    ]
                                  : [];
                          const analyze = (configuration: string, { runs, sources, recorded, added = [] }: { readonly runs: boolean; readonly sources: readonly string[]; readonly recorded: readonly string[]; readonly added?: readonly string[] }) => {
                              const log = invocationsOf(configuration);
                              const analyses = schemes.map(({ name: scheme }) => invoke('analyze', scheme, ...destination, ...added));
                              const cleaned = [...schemes.map(({ name: scheme }) => invoke('clean', scheme, ...added)), ...analyses];
                              return {
                                  runs: runs ? analyses : [],
                                  checks: Array.fromNullishOr(options.swiftlint).flatMap((config) => (sources.length === 0 ? [] : [['swiftlint', 'analyze', '--quiet', '--config', config, '--compiler-log-path', log, ...sources]])),
                                  log,
                                  ...(recorded.length > 0 && { recorded: { sources: recorded, rounds: runs ? [cleaned] : [analyses, cleaned] } }),
                              };
                          };
                          const lintInputs = Array.fromNullishOr(options.swiftlint).flatMap((config) => [NxWorkspace.fileset(config), { runtime: 'swiftlint version' }]);
                          const analyzed = { runs: true, sources: appSources, recorded: [...appSources, ...linted.flatMap(Struct.get('sources'))] };
                          const analysis = {
                              ...xcodeRun,
                              inputs: Array.dedupe([...actionInputs('analyze', [checkScope]), ...lintInputs]),
                              ...(Array.isReadonlyArrayNonEmpty(compiling) && { dependsOn: compiling }),
                              options: analyze(configurationOf('analyze'), analyzed),
                              configurations: Record.mapEntries(configured, (added, variant) => [variant.toLowerCase(), analyze(variant, { ...analyzed, added })]),
                              ...launched,
                              metadata: { description: `Analyzes each shared scheme for the architecture of this Mac only${appSources.length > 0 ? ', then runs the SwiftLint analyzer rules over the compiler invocation of its sources' : ''}`, help: Plugin.help('xcodebuild analyze -help', '-quiet') },
                          };
                          const checks = [
                              ...(hasNativeAnalysis || appSources.length > 0 || linted.length > 0 ? [runTarget('xcode', linted.length > 0 ? 'analyze' : 'check', analysis)] : []),
                              ...(Array.isReadonlyArrayNonEmpty(linted)
                                  ? [
                                        runTarget('xcode', 'check', {
                                            ...xcodeRun,
                                            weight: 1,
                                            inputs: Array.dedupe([...actionInputs('analyze', [checkScope]), ...lintInputs]),
                                            dependsOn: [targetName('analyze'), { projects: linted.map(({ member }) => member.name), target: targetName('check') }],
                                            options: { runs: [] },
                                            configurations: Record.mapKeys(
                                                Record.map(configured, () => ({ runs: [] })),
                                                (variant) => variant.toLowerCase(),
                                            ),
                                            ...launched,
                                            metadata: { description: 'Analyzes each shared scheme for the architecture of this Mac only, then runs the check of each Swift module' },
                                        }),
                                    ]
                                  : []),
                          ];
                          const targets: readonly TargetRow[] = [
                              ...codegen,
                              ...(schemes.length > 0
                                  ? [
                                        runTarget('xcode', 'build', {
                                            ...xcodeRun,
                                            cache: false,
                                            inputs: buildInputs,
                                            ...(Array.isReadonlyArrayNonEmpty(compiling) && { dependsOn: compiling }),
                                            options: { runs: builds, log: invocationsOf(configurationOf('build')) },
                                            configurations: Record.mapEntries(configured, (added, variant) => [variant.toLowerCase(), { runs: builds.map((argv) => [...argv, ...added]), log: invocationsOf(variant) }]),
                                            ...launched,
                                            metadata: { description: 'Builds each shared scheme for the architecture of this Mac only', help: Plugin.help('xcodebuild build -help', '-quiet') },
                                        }),
                                        ...(archived.length > 0
                                            ? [
                                                  runTarget('xcode', 'archive', {
                                                      ...xcodeRun,
                                                      inputs: packInputs,
                                                      dependsOn: [`^${buildTarget}`, ...generating],
                                                      options: { runs: archived.map(Struct.get('archiveRun')), outputs: archived.map(Struct.get('archiveOutput')) },
                                                      metadata: { description: 'Archives each scheme its archive action builds for release under the artifacts folder of this project', help: Plugin.help('xcodebuild archive -help', '-archivePath') },
                                                  }),
                                              ]
                                            : []),
                                        ...checks,
                                    ]
                                  : []),
                              ...Option.toArray(lead).map(({ name: scheme }) =>
                                  upgrade({
                                      technology: 'xcode',
                                      parallelism: false,
                                      inputs: buildInputs,
                                      ...(otherPackageNames.length > 0 && { dependsOn: [{ projects: otherPackageNames, target: upgradeTarget, params: 'forward' as const }] }),
                                      options: { commands: [{ executor: executor('upgrade'), options: { containers: [{ lock, ...(seed !== undefined && { seed }), resolve: [...exclusive, 'xcodebuild', '-resolvePackageDependencies', ...flags, ...cacheFlags, '-scheme', scheme] }] } }] },
                                      description: seed === undefined ? `Moves Package.resolved of ${name} to the newest releases its requirements allow` : `Links Package.resolved of ${name} to ${seed}, then resolves its packages`,
                                      help: 'xcodebuild -resolvePackageDependencies -help',
                                  }),
                              ),
                              ...Array.match(Array.dedupe(tests.flatMap(({ hosted, scheme }) => (hosted.length > 0 ? [scheme] : []))), {
                                  onEmpty: () => [],
                                  onNonEmpty: (hosting) => [
                                      runTarget('xcode', 'build-for-testing', {
                                          ...xcodeRun,
                                          cache: false,
                                          inputs: actionInputs('test', [testScope]),
                                          ...(Array.isReadonlyArrayNonEmpty(compiling) && { dependsOn: compiling }),
                                          options: { runs: hosting.map((scheme) => buildTests(scheme)), log: invocationsOf(configurationOf('test')) },
                                          metadata: { description: 'Builds the tests of every plan of each shared scheme once for the host suites running them', help: Plugin.help('xcodebuild build-for-testing -help', '-quiet') },
                                      }),
                                  ],
                              }),
                              ...(maxTestResults > 0
                                  ? [
                                        runTarget('xcode', 'test', {
                                            ...xcodeRun,
                                            inputs: testInputs,
                                            ...(Array.isReadonlyArrayNonEmpty(compiling) && { dependsOn: compiling }),
                                            options: configureTests(portableDefaults),
                                            ...(resolvedOutput !== undefined && { outputs: Array.makeBy(maxTestResults, (i) => `{options.results.${i}}`) }),
                                            configurations: { ...Record.mapEntries({ ...configured, ...SANITIZERS }, (added, variant) => [variant.toLowerCase(), configureTests(portableDefaults, added, variant)]), ...Record.map(plans, (rows) => configureTests(rows)) },
                                            ...launched,
                                            metadata: { description: 'Builds and tests the default test plan of each shared scheme, or a non-default plan under the configuration of its lowercase name', help: Plugin.help('xcodebuild test-without-building -help', '-quiet') },
                                        }),
                                    ]
                                  : []),
                              ...(installable.length > 0
                                  ? [
                                        {
                                            verb: 'install',
                                            technology: 'xcode' as const,
                                            target: {
                                                executor: executor('install'),
                                                ...compilation,
                                                dependsOn: [`^${buildTarget}`, ...generating],
                                                inputs: packInputs,
                                                options: { runs: installable.map(Struct.get('installed')), ...(resolvedOutput !== undefined && { symbols: join(resolvedOutput, 'dSYMs') }) },
                                                configurations: Record.map(debugged, (rows) => ({ runs: rows.map(Struct.get('installed')) })),
                                                metadata: { help: Plugin.help('xcodebuild install -help', '-jobs', '4') },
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
                                                weight: context.cores,
                                                cache: xcodeCacheable,
                                                dependsOn: [targetName('archive')],
                                                inputs: [...packInputs, { dependentTasksOutputFiles: '**/*' }, ...Array.fromNullishOr(options.exportOptions).map((at) => NxWorkspace.fileset(at)), { env: 'ASC_API_KEY_ID' }],
                                                options: { exports: archived.map(({ archive, packageDir }) => ({ archive, outputDir: packageDir })), outputs: archived.map(Struct.get('zipOutput')), ...(options.exportOptions !== undefined && { exportOptions: options.exportOptions }) },
                                                configurations: { release: { release: true, outputs: archived.map(Struct.get('dmgOutput')) } },
                                                metadata: { help: Plugin.help('man ditto', '--norsrc') },
                                            },
                                        },
                                    ]
                                  : []),
                              ...sparklePublish,
                          ];
                          const clean = lead.pipe(
                              Option.map(({ name: scheme }): CleanContribution => ({
                                  parallelism: false,
                                  commands: [invoke('clean', scheme)],
                                  patterns: [Glob.escape(join(xcodeCache, 'Products')), ...(resolvedOutput !== undefined && archived.length > 0 ? [Glob.escape(join(resolvedOutput, 'installation'))] : [])],
                                  cacheCommands: [{ command: [...exclusive, 'rm', '-rf', xcodeCache], when: ['test', '-d', xcodeCache] }],
                                  metadata: { description: `Removes the build folders of every scheme of ${built} and its installation folder, and under configuration cache the DerivedData, package checkouts, and test products of this checkout`, help: Plugin.help('xcodebuild clean -help', '-quiet') },
                              })),
                              Option.getOrUndefined,
                          );
                          return [
                              { file, root, name, technology: 'xcode', manifest: released && archived.length > 0 ? relative(root, file) : undefined, feed: feeds[0], buildFiles, targets, clean },
                              ...linted.map(({ member, sources }): ProjectPart => ({
                                  file,
                                  root: member.at,
                                  name: member.name,
                                  technology: 'xcode',
                                  targets: [
                                      runTarget('xcode', 'check', {
                                          ...xcodeRun,
                                          weight: 1,
                                          inputs: Array.dedupe([...actionInputs('analyze', [{ ...checkScope, packageMembers: reach([member]) }]), ...lintInputs]),
                                          dependsOn: [{ projects: [name], target: targetName('analyze') }],
                                          options: analyze(configurationOf('analyze'), { runs: false, sources, recorded: sources }),
                                          metadata: { description: `Runs the SwiftLint analyzer rules over the compiler invocation of ${member.name}`, help: Plugin.help('swiftlint analyze --help', '--quiet') },
                                      }),
                                  ],
                              })),
                              ...Array.dedupe(tests.flatMap(Struct.get('hosted'))).flatMap((member) =>
                                  Array.fromNullishOr(member.host).map((host): ProjectPart => {
                                      const eligible = tests.filter(({ hosted }) => hosted.includes(member));
                                      const primary = eligible.filter(Struct.get('default'));
                                      const hosting = primary.length > 0 ? primary : eligible;
                                      const variants = Array.groupBy(
                                          eligible.filter((row) => !hosting.includes(row)),
                                          ({ plan }) => plan.join('').toLowerCase(),
                                      );
                                      const reached = reach([member]);
                                      const selected = (rows: typeof hosting) => ({ runs: [], ...runTests(rows.map((row) => ({ ...row, bundle: [...row.bundle, member.name], selection: [`-only-testing:${member.name}`] }))) });
                                      const outputs = Record.reduce(variants, hosting.length, (max, rows) => Math.max(max, rows.length));
                                      return {
                                          file,
                                          root: member.at,
                                          name: member.name,
                                          technology: 'xcode',
                                          hosted: { host, deps: Array.dedupe(reached.map(rootOf)).filter((dep) => dep !== member.at && dep !== root) },
                                          targets: [
                                              runTarget('xcode', 'test-host', {
                                                  ...xcodeRun,
                                                  cache: false,
                                                  parallelism: false,
                                                  inputs: Array.dedupe([...[...basePaths, ...testScope.schemeFiles].flatMap((e) => (NxWorkspace.isContained(e) ? [NxWorkspace.fileset(e)] : [])), ...reached.flatMap(inputsOf), { runtime: 'xcodebuild -version' }]),
                                                  dependsOn: [{ projects: [name], target: targetName('build-for-testing') }],
                                                  options: selected(hosting),
                                                  ...(!Record.isEmptyReadonlyRecord(variants) && { configurations: Record.map(variants, selected) }),
                                                  ...(resolvedOutput !== undefined && { outputs: Array.makeBy(outputs, (i) => `{options.results.${i}}`) }),
                                                  metadata: { description: `Runs ${host} host tests of ${member.name} through the test plans of ${name}`, help: Plugin.help('xcodebuild test-without-building -help', '-quiet') },
                                              }),
                                          ],
                                      };
                                  }),
                              ),
                          ];
                      }),
                  ];

                  const [validGroups, conflictGroups] = Array.partition(Record.toEntries(Array.groupBy(allParts, Struct.get('root'))), (entry) => (entry[1].every(({ name }) => name === entry[1][0].name) ? Result.succeed(entry) : Result.fail(entry)));
                  const failures = new Map<string, Error>([
                      ...legacyProjects.map((file) => [file, new Cause.UnknownError(file, `${file}: no project.xcproj beside it`)] as const),
                      ...(required ? unavailable : []).map(([file, reason]) => [file, new Cause.UnknownError(file, reason)] as const),
                      ...xcodeFailures,
                      ...packageFailures,
                      ...conflictGroups.map(([root, group]) => [group[0].file, new Cause.UnknownError(root, `${root} holds projects named ${group.map(Struct.get('name')).join(' and ')}`)] as const),
                  ]);
                  const listedResources = Array.dedupe([...describedPackages.flatMap(({ targets }) => targets.flatMap(Struct.get('resources'))), ...analyzedContainers.flatMap(Struct.get('masters'))]).flatMap((at) => [escapeGlob(at), join(escapeGlob(at), '**/*')]);
                  const symlinks = yield* Effect.filterMapEffect(
                      (yield* listedResources.length > 0 ? glob(listedResources) : Effect.succeed(Array.empty<readonly string[]>())).flat(),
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
                  const linked = { sources: Array.dedupe(symlinks.map(({ entry }) => escapeGlob(entry))), listings: Array.dedupe([...listedResources, ...nativeGlobs, ...cmakeMarkers, ...clangHeaderGlobs]) };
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
                              return rows.some(({ target }) => target.inputs !== undefined) ? [...Array.dedupe(stated.filter((input) => !Predicate.isString(input) || !input.startsWith('!') || !held.has(input.slice(1).replace(/\/\*\*\/\*$/v, '')))), ...APPLE_TOOLCHAIN] : undefined;
                          },
                      );
                      return {
                          owner,
                          root,
                          project: {
                              name: owner.name,
                              metadata: { technologies: Array.dedupe(group.map(Struct.get('technology'))), platforms: [platform], ...(buildFiles.length > 0 && { buildFiles }), ...UndefinedOr.match(owner.hosted?.host ?? owner.bench?.host ?? owner.host, { onUndefined: Record.empty, onDefined: (host) => ({ host }) }) },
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
                                                  .map((input) => posix.relative('{workspaceRoot}', input.replace(/^!/v, '').replace('{projectRoot}', NxWorkspace.fileset(root))))
                                                  .filter(NxWorkspace.isContained)
                                                  .flatMap((pattern) => matched.getOrInsertComputed(pattern, () => symlinks.filter(({ entry }) => Glob.match(Glob.make(pattern, { dot: true }), entry)))),
                                          );
                                      const added = read(false).difference(read(true));
                                      return { ...row, target: added.size === 0 ? target : { ...target, inputs: Array.dedupe([...(target.inputs ?? []), ...added.values().map(Struct.get('fileset'))]) } };
                                  }),
                              ),
                              ...(Array.isReadonlyArrayNonEmpty(cleanParts) && {
                                  clean: {
                                      ...(cleanParts.some((item) => (item.commands?.length ?? 0) > 0) && { commands: cleanParts.flatMap(({ commands = [] }) => commands) }),
                                      ...(cleanParts.some((item) => (item.cacheCommands?.length ?? 0) > 0) && { cacheCommands: cleanParts.flatMap(({ cacheCommands = [] }) => cacheCommands) }),
                                      ...(cleanParts.some((item) => (item.patterns?.length ?? 0) > 0) && { patterns: Array.dedupe(cleanParts.flatMap(({ patterns = [] }) => patterns)) }),
                                      ...(cleanParts.some((item) => (item.cachePatterns?.length ?? 0) > 0) && { cachePatterns: Array.dedupe(cleanParts.flatMap(({ cachePatterns = [] }) => cachePatterns)) }),
                                      ...(cleanParts.some((item) => item.parallelism === false) && { parallelism: false }),
                                      ...Struct.pick(Array.lastNonEmpty(cleanParts), ['metadata']),
                                  },
                              }),
                          },
                      };
                  });
                  const projectsByOwnerFile = new Map(Record.toEntries(Array.groupBy(assembled, ({ owner }) => owner.file)).map(([ownerFile, held]) => [ownerFile, Record.fromIterableWith(held, ({ root, project }) => [root, project] as const)] as const));
                  const hostedEdges = (file: string) => allParts.flatMap(({ file: owner, root, hosted }): readonly RawProjectGraphDependency[] => (owner === file && hosted !== undefined ? hosted.deps.map((target) => ({ source: root, target, type: DependencyType.implicit })) : []));
                  const containerEdgesByFile = new Map(
                      analyzedContainers.map(
                          ({ file, root, projects, products, masters }) =>
                              [
                                  file,
                                  Array.dedupeWith(
                                      [
                                          ...hostedEdges(file),
                                          ...(Array.isReadonlyArrayNonEmpty(masters) ? iconography : []).map((target): RawProjectGraphDependency => ({ source: root, target, type: DependencyType.implicit })),
                                          ...projects
                                              .flatMap((at) => packageAt(at).map((local) => [local, products[at]] as const))
                                              .filter(([local]) => local.root !== root)
                                              .flatMap(([local, named]) => linkedTargets(local, named))
                                              .map(rootOf)
                                              .filter((target) => target !== root)
                                              .map((target): RawProjectGraphDependency => ({ source: root, target, type: DependencyType.implicit })),
                                      ],
                                      (a, b) => a.source === b.source && a.target === b.target,
                                  ),
                              ] as const,
                      ),
                  );
                  const entryOf = (file: string, { available, edges, globs, packages }: { readonly available: boolean; readonly edges: readonly RawProjectGraphDependency[]; readonly globs: readonly string[]; readonly packages: readonly DescribedPackage[] }) =>
                      available
                          ? {
                                projects: projectsByOwnerFile.get(file) ?? {},
                                edges,
                                sources: packages.some((pkg) => pkg.targets.some(({ at }) => nativeRootOf(at) !== at)) ? [] : Array.dedupe([...globs, ...packages.flatMap(Struct.get('sources')), ...linked.sources]),
                                listings: Array.dedupe([...linked.listings, ...packages.flatMap(Struct.get('listings'))]),
                                installed: [...reader.installed, ...xcconfigInstalled],
                                environment: [...SwiftPackage.environment, 'XCODE_XCCONFIG_FILE'],
                                warnings: warningsFor(file),
                            }
                          : { warnings: warningsFor(file) };
                  const containerEntryFor = (file: string) => {
                      const container = analyzedContainers.find((e) => e.file === file);
                      const referred = container?.schemes.flatMap(({ actions }) => Record.values(actions).flatMap((bs) => bs.map(Struct.get('container')))) ?? [];
                      const subProjects = nativeClosure([...referred, ...(container?.projects ?? []), ...Array.fromNullishOr(container?.path)]);
                      const containerGlobs = Array.dedupe([
                          escapeGlob(file),
                          WORKSPACE_SCHEME_GLOB,
                          ...(container === undefined ? [] : [posix.join(escapeGlob(container.path), 'xcshareddata', 'xcschemes', '*.xcscheme'), ...container.inputs.filter(NxWorkspace.isWorkspacePath).map(escapeGlob)]),
                          ...subProjects.flatMap((sub) => [escapeGlob(sub.file), posix.join(escapeGlob(sub.path), 'xcshareddata', 'xcschemes', '*.xcscheme'), ...sub.inputs.filter(NxWorkspace.isWorkspacePath).map(escapeGlob)]),
                      ]);
                      return entryOf(file, { available: Option.isNone(xcodeReport.missing), edges: containerEdgesByFile.get(file) ?? [], globs: containerGlobs, packages: packageClosure([...referred, ...(container?.projects ?? []), ...subProjects.flatMap(Struct.get('projects'))].flatMap(packageAt)) });
                  };
                  return (file: string) =>
                      UndefinedOr.match(failures.get(file), {
                          onDefined: Effect.fail,
                          onUndefined: () =>
                              Match.value(basename(file)).pipe(
                                  Match.when('Package.swift', () =>
                                      entryOf(file, {
                                          available: Array.isReadonlyArrayNonEmpty(reader.installed),
                                          edges: [...(edgesByFile.get(file) ?? []), ...hostedEdges(file)],
                                          globs: [...['**/Package.swift', '**/{Info.plist,*.entitlements}'].map((p) => join(escapeGlob(dirname(file)), p)), WORKSPACE_SCHEME_GLOB, ...xcconfigOverride.map(escapeGlob)],
                                          packages: packageClosure(packageAt(dirname(file))),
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
