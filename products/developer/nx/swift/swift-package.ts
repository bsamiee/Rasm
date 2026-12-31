import { delimiter, extname, isAbsolute, join, posix, resolve } from 'node:path';
import { platform } from 'node:process';
import { pathToFileURL } from 'node:url';
import { escapeGlob } from '@nx/devkit';
import { isCI, quoteShellArg } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import type { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Config, Duration, Effect, FileSystem, Glob, Option, Record, Result, Schema, SemVer, Struct } from 'effect';
import { multiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import which from 'which';
import { runDeveloperTool } from '#/run-developer-tool';

// --- [VALUES] --------------------------------------------------------------------------

const DEFAULT_SOURCE_DIRS = ['Sources', 'Source', 'src', 'srcs'] as const;
const SPECIAL_DIRS: Record.ReadonlyRecord<string, string> = { test: 'Tests', plugin: 'Plugins' };
const FIXED_MODULE_TYPES: Record.ReadonlyRecord<string, 'SystemLibraryTarget' | 'PluginTarget' | 'BinaryTarget'> = { system: 'SystemLibraryTarget', plugin: 'PluginTarget', binary: 'BinaryTarget' };
const FRAMEWORK_HOSTS = { Metal: 'metal', MetalFX: 'metal', Vision: 'vision' } as const;
const OBJC_FLAGS = ['-fobjc-arc', '-fmodules'] as const;
const CLANG_LANGUAGES = {
    c: { extensions: ['.c'], language: 'c', flags: [] },
    'objective-c': { extensions: ['.m'], language: 'c', flags: OBJC_FLAGS },
    'c++': { extensions: ['.C', '.cc', '.cp', '.cpp', '.cxx', '.c++', '.cppm', '.ixx'], language: 'cxx', flags: [] },
    'objective-c++': { extensions: ['.mm'], language: 'cxx', flags: OBJC_FLAGS },
} as const;
const CLANG_EXTENSIONS: ReadonlySet<string> = new Set(Record.values(CLANG_LANGUAGES).flatMap(({ extensions }) => extensions));
const COMPILER_RELEASE = /Swift version (?<major>\d+)\.(?<minor>\d+)/v;
const TOOLS_RELEASE = /^\u{FEFF}?\/\/\s*swift-tools-version:\s*(?<major>\d+)\.(?<minor>\d+)/v;
const LITERAL_PATH = /"(?<path>[^\n"\/\\]+(?:\/[^\n"\/\\]+)+)"/gv;
const BUILD_CACHING = { flag: '--enable-build-caching', text: '6.5', rank: 6005 } as const;
const STANDARD_FLAG = /^--?std=/v;
const BENCHMARK_PLUGIN = 'BenchmarkPlugin';
const TOOLCHAIN_ENVIRONMENT = ['DEVELOPER_DIR', 'TOOLCHAINS', 'EXTERNAL_TOOLCHAINS_DIR'] as const;
const UNBOUNDED = { concurrency: 'unbounded' } as const;
const SDK = 'macosx';
const SELECTED_DEVELOPER_FOLDER = '/var/db/xcode_select_link';
const PLATFORMS = Option.toArray(NxWorkspace.platform(SDK));
const IS_SUPPORTED = PLATFORMS.some((system) => system === platform);
const TIME_LIMIT = Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_SWIFT_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600), Config.map(Duration.seconds));

// --- [TYPES] ---------------------------------------------------------------------------

interface InferenceContext extends Pick<Plugin['Context'], 'workspaceRoot' | 'cacheRoot'> {
    readonly answers: Plugin['Context']['answers'];
}

const Strings = NxWorkspace.listOf(Schema.String);
const SettingValue = Schema.Struct({ value: Schema.String }).pipe(Schema.encodeKeys({ value: '_0' }), Schema.optionalKey);
const TargetDependency = Schema.TupleWithRest(Schema.Tuple([Schema.String, Schema.Unknown]), [Schema.Unknown]).pipe(Schema.optionalKey);
const ProductDependency = Schema.TupleWithRest(Schema.Tuple([Schema.String, Schema.NullOr(Schema.String)]), [Schema.Unknown]).pipe(Schema.optionalKey);
const Settings = NxWorkspace.listOf(
    Schema.Struct({
        tool: Schema.String,
        condition: Schema.Struct({ config: Schema.optionalKey(Schema.String), platformNames: Strings }).pipe(Schema.optionalKey),
        kind: Schema.Struct({ ...Struct.Record(['define', 'headerSearchPath', 'linkedFramework'], SettingValue), unsafeFlags: Schema.Struct({ value: Strings }).pipe(Schema.encodeKeys({ value: '_0' }), Schema.optionalKey), defaults: Schema.Struct({}).pipe(Schema.optionalKey) }),
    }),
);
const RemoteDependency = Schema.Struct({
    identity: Schema.String,
    location: Schema.Struct({ remote: NxWorkspace.listOf(Schema.Struct({ urlString: Schema.String })) }),
    requirement: Schema.Struct({ range: NxWorkspace.listOf(Schema.Struct({ lowerBound: Schema.SemVerFromString, upperBound: Schema.SemVerFromString })), exact: NxWorkspace.listOf(Schema.SemVerFromString) }),
});
const PlatformVersions = NxWorkspace.listOf(Schema.Struct({ platformName: Schema.String, version: Schema.String }));
const Dumped = Schema.fromJsonString(
    Schema.Struct({
        name: Schema.String,
        defaultSettings: Settings,
        platforms: PlatformVersions,
        ...Struct.Record(['cLanguageStandard', 'cxxLanguageStandard'], Schema.NonEmptyString.pipe(Schema.NullOr, Schema.optionalKey)),
        products: Schema.Array(Schema.Struct({ name: Schema.String, targets: Schema.Array(Schema.String), type: Schema.Struct({ executable: Schema.optionalKey(Schema.Null), library: Schema.optionalKey(Schema.Tuple([Schema.Literals(['automatic', 'static', 'dynamic'])])) }) })),
        dependencies: Schema.Array(Schema.Struct({ fileSystem: Schema.Struct({ identity: Schema.String, path: Schema.String, nameForTargetDependencyResolutionOnly: Schema.optionalKey(Schema.String) }).pipe(Schema.Array, Schema.optionalKey), sourceControl: NxWorkspace.listOf(RemoteDependency) })),
        targets: Schema.Array(
            Schema.Struct({
                name: Schema.String,
                type: Schema.String,
                ...Struct.Record(['path', 'pkgConfig', 'publicHeadersPath'], Schema.String.pipe(Schema.NullOr, Schema.optionalKey)),
                sources: Schema.Array(Schema.String).pipe(Schema.NullOr, Schema.optionalKey),
                exclude: Strings,
                resources: NxWorkspace.listOf(Schema.Struct({ path: Schema.String })),
                settings: Settings,
                dependencies: Schema.Array(Schema.Struct({ byName: TargetDependency, target: TargetDependency, product: ProductDependency })),
                pluginUsages: Schema.Struct({ plugin: ProductDependency }).pipe(Schema.Array, Schema.NullOr, Schema.withDecodingDefaultKey(Effect.succeed(null))),
            }),
        ),
    }),
);
const decodeRemotes = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ dependencies: Schema.Array(Schema.Struct({ sourceControl: NxWorkspace.listOf(RemoteDependency) })) })));
const decodePlatforms = Schema.decodeEffect(Schema.Struct({ platforms: PlatformVersions }).pipe(Schema.fromJsonString));
const decodeTargetInfo = Schema.decodeEffect(Schema.Struct({ compilerVersion: Schema.NonEmptyString, paths: Schema.Struct({ runtimeResourcePath: Schema.NonEmptyString }), target: Schema.Struct({ unversionedTriple: Schema.NonEmptyString }) }).pipe(Schema.fromJsonString));
const PublishedFiles = Schema.fromJsonString(Schema.Struct({ files: Strings }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseRelease = (pattern: RegExp) => (text: string) => Option.fromNullishOr(pattern.exec(text)?.groups).pipe(Option.map(({ major, minor }) => ({ text: `${major}.${minor}`, rank: Number(major) * 1000 + Number(minor) })));
const macOSVersion = ({ platforms }: { readonly platforms: typeof PlatformVersions.Type }) => Array.findFirst(platforms, ({ platformName }) => platformName === 'macos').pipe(Option.map(Struct.get('version')));
const deploymentArguments = (hostTriple: Option.Option<string>, version: Option.Option<string>) => Option.toArray(Option.all([hostTriple.pipe(Option.filter((triple) => triple.endsWith('-apple-macosx') || triple.endsWith('-apple-macos'))), version])).flatMap(([host, minimum]) => ['--triple', `${host}${minimum}`]);
const withTimeLimit =
    (subject: string) =>
    <A, E, R>(effect: Effect.Effect<A, E, R>) =>
        Effect.flatMap(TIME_LIMIT, (duration) => Effect.timeoutOrElse(effect, { duration, orElse: () => NxError.of({ _tag: 'Refused', detail: `timed out after ${Duration.format(duration)}, NX_SWIFT_PROJECT_GRAPH_TIMEOUT sets the limit in seconds` }, subject) }));
const inspectToolchain = Effect.gen(function* () {
    const fs = yield* FileSystem.FileSystem;
    const selection = yield* Config.all(Record.map(Struct.Record(TOOLCHAIN_ENVIRONMENT, Config.NonEmptyString), (read, name) => Config.option(read(name))));
    const read = (argv: Array.NonEmptyReadonlyArray<string>) => Effect.map(runDeveloperTool(argv), ({ stdout }) => stdout.trim());
    const developer = Effect.firstSuccessOf([Effect.fromOption(selection.DEVELOPER_DIR), fs.readLink(SELECTED_DEVELOPER_FOLDER), read(['xcode-select', '--print-path'])]).pipe(Effect.tap(fs.access));
    const swift = Effect.promise(() => which('swift', { nothrow: true })).pipe(Effect.flatMap(Effect.fromNullishOr));
    const release = Effect.map(developer, (developerFolder) => join(developerFolder, '..', 'version.plist'));
    const { markers, frontend } = IS_SUPPORTED ? { markers: [release], frontend: ['xcrun', '--sdk', SDK, 'swift-frontend'] as const } : { markers: Array.empty<typeof release>(), frontend: ['swift-frontend'] as const };
    const toolchainPaths = yield* Effect.all([...markers, swift], UNBOUNDED).pipe(Effect.orElseSucceed(Array.empty<string>));
    const targetInfo = yield* Effect.option(toolchainPaths.length === 0 ? Effect.fail(undefined) : Effect.flatMap(read([...frontend, '-print-target-info']), decodeTargetInfo));
    const installedPaths = Array.dedupe([...toolchainPaths, ...Option.toArray(targetInfo).map(({ paths }) => join(paths.runtimeResourcePath, '..', '..', 'bin', 'swift'))]);
    const version = Option.map(targetInfo, Struct.get('compilerVersion'));
    return { installed: installedPaths, executables: ['swift', frontend[0]], compiler: Option.flatMap(version, parseRelease(COMPILER_RELEASE)), hostTriple: Option.map(targetInfo, ({ target }) => target.unversionedTriple) };
}).pipe(Effect.cachedWithTTL(Duration.zero), Effect.runSync);

const compilerFlags = (language: 'c' | 'cxx', flags: readonly string[], fallback?: string | null) => {
    const standard = flags.findLastIndex((flag) => STANDARD_FLAG.test(flag) && flag.includes('++') === (language === 'cxx'));
    return [...flags.filter((flag, index) => index === standard || !STANDARD_FLAG.test(flag)), ...(standard === -1 ? Array.fromNullishOr(fallback).map((name) => `-std=${name}`) : [])];
};
const binPath = (scratch: string, configuration: 'Debug' | 'Release') => posix.join(scratch, 'out', 'Products', configuration);
const manifestCache = (dynamic: boolean) => (dynamic ? ['--manifest-cache', 'none'] : []);
const scratchPath = (cacheRoot: string, folder: string) => posix.join(cacheRoot, 'swiftpm', folder, '.build');
const packageLocation = (folder: string, dump: typeof Dumped.Type) => ({ folder, localDependencies: dump.dependencies.flatMap(({ fileSystem = [] }) => fileSystem.map(({ identity, path, nameForTargetDependencyResolutionOnly }) => ({ key: (nameForTargetDependencyResolutionOnly ?? identity).toLowerCase(), path }))) });
const SwiftPackage = {
    link: <P extends ReturnType<typeof packageLocation>>(workspaceRoot: string, packages: readonly P[]) => {
        const folders = new Map(packages.map((local) => [resolve(workspaceRoot, local.folder), local] as const));
        const packageAt = (folder: string) => Array.fromNullishOr(folders.get(resolve(workspaceRoot, folder)));
        const dependencies = new Map(packages.map((local) => [local, local.localDependencies.flatMap(({ key, path }) => packageAt(path).map((owner) => ({ key, owner })))] as const));
        const providers = (local: P, name: string | null = null) => {
            const requested = name?.toLowerCase();
            return (dependencies.get(local) ?? []).filter(({ key }) => requested === undefined || requested === key).map(Struct.get('owner'));
        };
        return { packageFolders: new Set(folders.keys()), packageAt, providers };
    },
    platforms: PLATFORMS,
    isSupported: IS_SUPPORTED,
    sdk: SDK,
    toolchainInputs: [{ runtime: `xcrun --sdk ${SDK} swift-frontend -print-target-info | plutil -extract compilerVersion raw - && xcrun --sdk ${SDK} --show-sdk-build-version && uname -sm` }, { env: 'TOOLCHAINS' }, { env: 'EXTERNAL_TOOLCHAINS_DIR' }],
    buildCaching: (dynamicManifest: boolean) => [BUILD_CACHING.flag, ...manifestCache(dynamicManifest), ...(dynamicManifest ? ['--disable-build-manifest-caching'] : [])],
    clang: { languages: CLANG_LANGUAGES, extensions: CLANG_EXTENSIONS, compilerFlags },
    home: { variable: 'HOME', links: ['Library/Caches/org.swift.swiftpm'], copies: ['Library/org.swift.swiftpm/configuration/*.json'] },
    scratchPath,
    readDeployment: Effect.fnUntraced(function* ({ cwd, scratch, environment, dynamicManifest }: { readonly cwd: string; readonly scratch: string; readonly environment: Record.ReadonlyRecord<string, string>; readonly dynamicManifest: boolean }) {
        const options = { cwd, env: environment };
        const [manifest, { compilerVersion, target }] = yield* Effect.all(
            [
                runDeveloperTool(['swift', 'package', '--scratch-path', scratch, ...manifestCache(dynamicManifest), 'dump-package'], options).pipe(Effect.flatMap(({ stdout }) => decodePlatforms(stdout))),
                runDeveloperTool(['swift', '-print-target-info'], options).pipe(Effect.flatMap(({ stdout }) => decodeTargetInfo(stdout))),
            ],
            UNBOUNDED,
        );
        return { toolchain: compilerVersion, args: deploymentArguments(Option.some(target.unversionedTriple), macOSVersion(manifest)) };
    }),
    remoteDependencies: (folder: string, { cwd, scratch }: { readonly cwd: string; readonly scratch: string }) =>
        runDeveloperTool(['swift', 'package', '--package-path', folder, '--scratch-path', scratch, 'dump-package'], { cwd }).pipe(
            Effect.flatMap(({ stdout }) => decodeRemotes(stdout)),
            Effect.map(({ dependencies }) => dependencies.flatMap(Struct.get('sourceControl'))),
        ),
    binPath,
    open: Effect.fnUntraced(function* ({ workspaceRoot, cacheRoot, answers }: InferenceContext, manifests: readonly string[]) {
        const fs = yield* FileSystem.FileSystem;
        const { installed, executables, compiler, hostTriple } = yield* inspectToolchain.pipe(withTimeLimit(workspaceRoot));
        const parseManifest = (file: string, text = '') => {
            const folder = posix.dirname(file);
            const environment = Array.dedupe(text.matchAll(/\b(?:Context|ProcessInfo\.processInfo)\.environment\s*\[\s*"(?<name>[^"\\]+)"\s*\]/gv).flatMap(({ groups }) => Array.fromNullishOr(groups?.['name'])));
            const readsDirectories = /\bFileManager\s*(?:\.|\()/v.test(text);
            const readsFiles = readsDirectories || /\b(?:Data|String)\s*\(\s*contentsOf:/v.test(text);
            const maps = readsFiles && text.includes('module.modulemap') ? [posix.join(escapeGlob(folder), '**/module.modulemap')] : [];
            const sources = [escapeGlob(file), posix.join(escapeGlob(folder), 'Package@swift-*.swift'), ...maps];
            return { folder, readsDirectories, dynamicManifest: readsFiles || environment.length > 0, maps, environment, sources };
        };
        const entries = yield* Effect.forEach(
            installed.length === 0 ? [] : manifests,
            Effect.fnUntraced(function* (file) {
                const result = yield* Effect.result(fs.readFileString(resolve(workspaceRoot, file)));
                const text = Result.getOrUndefined(result) ?? '';
                const requirements = [...Option.toArray(parseRelease(TOOLS_RELEASE)(text)).map((release) => ({ ...release, subject: 'swift-tools-version' })), { ...BUILD_CACHING, subject: `swift build ${BUILD_CACHING.flag}` }];
                const refusals = Option.toArray(compiler).flatMap((running) =>
                    requirements.filter(({ rank }) => rank > running.rank).map(({ subject, text: requiredVersion }) => NxError.of({ _tag: 'Unsupported', expected: `Swift ${requiredVersion} for ${subject}`, actual: `Swift ${running.text} of ${TOOLCHAIN_ENVIRONMENT.join(', ')}` }, file)),
                );
                return { file, result, refusals, inputs: parseManifest(file, text) };
            }),
            UNBOUNDED,
        );
        const byFile = new Map(entries.map((entry) => [entry.file, entry]));
        const manifestInputs = (file: string) => byFile.get(file)?.inputs ?? parseManifest(file);
        const supported = entries.filter(({ refusals }) => refusals.length === 0);
        const dumps = yield* answers({
            name: NxWorkspace.readPackageManifest(import.meta.url).name,
            key: installed.join(delimiter),
            schema: Dumped,
            files: supported.filter(({ result }) => Result.isSuccess(result)).map(Struct.get('file')),
            tracks: ({ targets }, file) => {
                const { folder, readsDirectories, sources, maps, environment } = manifestInputs(file);
                const listings = readsDirectories ? targets.flatMap(({ path }) => Array.fromNullishOr(path)).map((path) => posix.join(escapeGlob(posix.join(folder, path)), '**/*')) : [];
                return { sources, listings: [...maps, ...listings], installed, environment: [...TOOLCHAIN_ENVIRONMENT, ...environment], executables };
            },
            answer: (stale) =>
                Effect.forEach(
                    stale,
                    (file) => {
                        const { folder, dynamicManifest } = manifestInputs(file);
                        return runDeveloperTool(['swift', 'package', '--package-path', folder, '--scratch-path', scratchPath(cacheRoot, folder), '--experimental-skip-acquiring-lock', ...manifestCache(dynamicManifest), 'dump-package'], { cwd: workspaceRoot }).pipe(
                            Effect.flatMap(({ stdout }) => Schema.decodeEffect(Dumped)(stdout)),
                            withTimeLimit(file),
                            Effect.result,
                            Effect.map((dump) => [file, dump] as const),
                        );
                    },
                    UNBOUNDED,
                ).pipe(Effect.map(Record.fromEntries)),
        });
        const realPath = (path: string) =>
            fs.realPath(join(workspaceRoot, path)).pipe(
                Effect.map((real) => Option.getOrElse(Option.liftPredicate(NxWorkspace.relativize(workspaceRoot, real), NxWorkspace.isWorkspacePath), () => path)),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(path)),
            );
        return {
            available: installed.length > 0,
            installed: [...(IS_SUPPORTED ? [SELECTED_DEVELOPER_FOLDER] : []), ...installed],
            executables,
            manifests: supported.map(Struct.get('file')),
            sources: manifests.flatMap((file) => manifestInputs(file).sources),
            environment: [...TOOLCHAIN_ENVIRONMENT, ...manifests.flatMap((file) => manifestInputs(file).environment)],
            warnings: entries.flatMap(Struct.get('refusals')).map(Struct.get('message')),
            read: Effect.fnUntraced(function* (file: string) {
                const {
                    inputs: { folder, dynamicManifest, maps, environment, sources },
                    refusals,
                    result,
                } = yield* Effect.fromNullishOr(byFile.get(file));
                yield* Effect.forEach(refusals, Effect.fail, { discard: true });
                yield* Effect.fromResult(result);
                const dump = yield* Effect.flatMap(Effect.fromNullishOr(dumps.get(file)), Effect.fromResult);
                const names = new Set(dump.targets.map(Struct.get('name')));
                const plugins = new Set(dump.targets.filter(({ type }) => type === 'plugin').map(Struct.get('name')));
                const manifest = Array.fromNullishOr(NxWorkspace.findManifest(pathToFileURL(join(workspaceRoot, file)).href))
                    .map((manifestPath) => NxWorkspace.relativize(workspaceRoot, manifestPath))
                    .filter(NxWorkspace.isContained);
                const publishedGlobs = (yield* Effect.forEach(manifest, (manifestPath) => Effect.map(NxWorkspace.decodeFile(PublishedFiles, manifestPath, { root: workspaceRoot }), ({ files }) => files.map((entry) => Glob.make(posix.join(posix.dirname(manifestPath), entry)))))).flat();
                const single = dump.targets.filter(({ type }) => type === 'regular' || type === 'executable').length === 1;
                const version = macOSVersion(dump);
                const deployment = Option.toArray(version).map((minimum) => `-mmacosx-version-min=${minimum}`);
                const searchPathsOf = (flags: readonly string[]) => Array.dedupe(flags.filter((flag) => flag.startsWith('-I') && flag.length > 2).map((flag) => flag.slice(2)));
                const headerInputs = (paths: readonly string[]) => paths.filter(NxWorkspace.isWorkspacePath).map((dir) => NxWorkspace.fileset(dir, '**/*.{h,hh,hpp,hxx,inl,ipp,modulemap,apinotes,tpp}'));
                const hasBenchmarks = dump.targets.some(({ pluginUsages }) => pluginUsages?.some(({ plugin }) => plugin?.[0] === BENCHMARK_PLUGIN));
                const manifestInput = (pattern: string) => posix.join('{workspaceRoot}', pattern);
                const inputs = [...Array.difference(sources, maps).map(manifestInput), NxWorkspace.fileset(folder, '.swiftpm/configuration/*.json'), ...environment.map((env) => ({ env }))];
                const targetFolders = yield* Effect.forEach(
                    dump.targets,
                    Effect.fnUntraced(function* (target) {
                        const special = SPECIAL_DIRS[target.type];
                        const candidates = special === undefined ? [...DEFAULT_SOURCE_DIRS.map((dir) => `${dir}/${target.name}`), ...(single ? DEFAULT_SOURCE_DIRS : [])] : [`${special}/${target.name}`, special];
                        const path = target.path ?? Option.getOrElse(yield* Effect.findFirst(candidates, (candidate) => fs.exists(resolve(workspaceRoot, folder, candidate))), () => candidates[0] ?? '');
                        const declaredPath = NxWorkspace.normalizeRoot(posix.join(folder, path));
                        return { ...target, declaredPath, targetPath: yield* realPath(declaredPath) };
                    }),
                    UNBOUNDED,
                );
                const listings = targetFolders.map(({ targetPath }) => posix.join(escapeGlob(targetPath), '**/*'));
                const folderFiles = yield* Effect.tryPromise({ try: () => (listings.length === 0 ? Promise.resolve([]) : multiGlobWithWorkspaceContext(workspaceRoot, listings)), catch: NxError.from({ _tag: 'Unavailable' }, 'Swift package sources') });
                const explicit = new Set(dump.products.filter(({ type }) => 'executable' in type).flatMap(Struct.get('targets')));
                const implicit = dump.targets.filter(({ type, name }) => type === 'executable' && !explicit.has(name)).map(({ name }) => ({ name, targets: [name], type: { executable: null } }));
                const products = [...dump.products, ...implicit].map(({ name, targets: members, type }: (typeof dump.products)[number]) => {
                    const executable = 'executable' in type;
                    const dynamic = type.library?.[0] === 'dynamic';
                    return { name, targets: members, executable, dynamic, binaries: [...(executable ? [name] : []), ...(dynamic ? [`lib${name}.dylib`] : [])] };
                });
                const targets = yield* Effect.forEach(
                    targetFolders,
                    Effect.fnUntraced(function* ({ targetPath, declaredPath, ...target }, index) {
                        const files = (folderFiles[index] ?? []).toSorted();
                        const isUnder = (paths: readonly string[]) => (entry: string) => paths.some((path) => NxWorkspace.isContained(posix.relative(posix.join(targetPath, path), entry)));
                        const excludes = isUnder(target.exclude);
                        const resources = isUnder(target.resources.map(Struct.get('path')));
                        const included = files.filter((entry) => !excludes(entry));
                        const selected = target.sources === undefined || target.sources === null ? included : included.filter(isUnder(target.sources));
                        const compiled = target.resources.length === 0 ? selected : selected.filter((entry) => !resources(entry));
                        const clang = !compiled.some((entry) => extname(entry) === '.swift') && compiled.some((entry) => CLANG_EXTENSIONS.has(extname(entry)));
                        const module = Record.get(FIXED_MODULE_TYPES, target.type).pipe(Option.getOrElse(() => (clang ? ('ClangTarget' as const) : ('SwiftTarget' as const))));
                        const headerRoots: Partial<Record<typeof module, string>> = { SystemLibraryTarget: targetPath, ClangTarget: posix.join(targetPath, target.publicHeadersPath ?? 'include') };
                        const headerRoot = headerRoots[module];
                        const settings = Record.values(Record.union(Array.groupBy(dump.defaultSettings, Struct.get('tool')), Array.groupBy(target.settings, Struct.get('tool')), (base, own) => own.flatMap((row) => (row.kind.defaults === undefined ? [row] : base))))
                            .flat()
                            .filter(({ kind }) => kind.defaults === undefined);
                        const active = settings.filter(({ condition: { config = 'debug', platformNames = [] } = {} }) => config === 'debug' && (platformNames.length === 0 || platformNames.includes('macos')));
                        const flagsOf = (language: 'c' | 'cxx' | 'swift') => {
                            const args = active
                                .filter(({ tool }) => tool === language)
                                .flatMap(({ kind: { define, headerSearchPath, unsafeFlags } }) => [...Array.fromNullishOr(define).map(({ value }) => `-D${value}`), ...Array.fromNullishOr(headerSearchPath).map(({ value }) => `-I${resolve(workspaceRoot, targetPath, value)}`), ...(unsafeFlags?.value ?? [])]);
                            const flags = language === 'swift' ? args.filter((_, position) => args[position - 1] === '-Xcc') : args;
                            return flags.flatMap((flag, position) => {
                                const path = flag.slice(2) || flags[position + 1];
                                const argument = flag.startsWith('-I') && path !== undefined ? `-I${NxWorkspace.relativize(workspaceRoot, resolve(workspaceRoot, folder, path))}` : flag;
                                return flags[position - 1] === '-I' ? [] : [argument];
                            });
                        };
                        const stated = (setting: 'define' | 'headerSearchPath', ...tools: readonly string[]) => active.filter(({ tool }) => tools.includes(tool)).flatMap(({ kind }) => Array.fromNullishOr(kind[setting]?.value));
                        const c = flagsOf('c');
                        const cxx = flagsOf('cxx');
                        const importer = flagsOf('swift');
                        const searchPaths = searchPathsOf([...c, ...cxx]);
                        const usages = (target.pluginUsages ?? []).flatMap(({ plugin }) => Array.fromNullishOr(plugin));
                        const references = [
                            ...target.dependencies.flatMap(({ byName, target: sibling, product }) => [...Array.fromNullishOr(byName ?? sibling).map(([used]) => ({ used, owner: null, local: names.has(used) })), ...Array.fromNullishOr(product).map(([used, owner]) => ({ used, owner, local: false }))]),
                            ...usages.map(([used, owner]) => ({ used, owner, local: owner === null && plugins.has(used) })),
                        ];
                        const frameworks = new Set(settings.flatMap(({ tool, kind: { linkedFramework } }) => (tool === 'linker' ? Array.fromNullishOr(linkedFramework?.value) : [])));
                        const literals = yield* Effect.forEach(
                            target.type === 'plugin' ? included.filter((entry) => extname(entry) === '.swift') : [],
                            (entry) =>
                                Effect.map(fs.readFileString(resolve(workspaceRoot, entry)), (text) =>
                                    text
                                        .matchAll(LITERAL_PATH)
                                        .flatMap(({ groups }) => Array.fromNullishOr(groups?.['path']))
                                        .map((path) => posix.join(folder, path))
                                        .filter(NxWorkspace.isWorkspacePath)
                                        .toArray(),
                                ),
                            UNBOUNDED,
                        );
                        const reads = yield* Effect.forEach(
                            Array.dedupe(literals.flat()),
                            Effect.fnUntraced(function* (path) {
                                const holdsTargets = targetFolders.some((sibling) => NxWorkspace.isContained(posix.relative(path, sibling.targetPath)));
                                const inputsByType: Record.ReadonlyRecord<string, readonly string[]> = { File: [NxWorkspace.fileset(path)], Directory: holdsTargets ? headerInputs([path]) : [NxWorkspace.fileset(path, '**/*')] };
                                return Option.flatMap(yield* Effect.option(fs.stat(resolve(workspaceRoot, path))), ({ type }) => Record.get(inputsByType, type)).pipe(Option.getOrElse(Array.empty<string>));
                            }),
                            UNBOUNDED,
                        );
                        const links = (yield* Effect.forEach(files.filter(resources), (entry) => Effect.map(realPath(entry), (real) => ({ entry, real })), UNBOUNDED)).filter(({ entry, real }) => entry !== real);
                        const excludedPaths = (usages.every(([used]) => used === BENCHMARK_PLUGIN) ? target.exclude : []).map((row) => posix.join(targetPath, row)).filter((path) => headerRoot === undefined || !NxWorkspace.isContained(posix.relative(headerRoot, path)));
                        const implementations = module === 'SystemLibraryTarget' ? files.filter((entry) => CLANG_EXTENSIONS.has(extname(entry))) : [];
                        const pkgConfig = target.pkgConfig?.match(/\S+/gv) ?? [];
                        const suite = hasBenchmarks && target.type === 'executable';
                        const inMetal = isUnder(['Metal']);
                        const shaders = files.filter((entry) => extname(entry) === '.metal' && (headerRoot !== undefined || inMetal(entry) || compiled.includes(entry)));
                        return {
                            name: target.name,
                            type: target.type,
                            moduleType: module,
                            pkgConfig,
                            searchPaths,
                            path: targetPath,
                            sources: (module === 'ClangTarget' ? compiled : included).map((entry) => posix.relative(targetPath, entry)),
                            headerRoot,
                            files,
                            compilationConditions: stated('define', 'swift'),
                            preprocessorDefinitions: stated('define', 'c', 'cxx').map((definition) => `-D${definition}`),
                            headerSearchPaths: stated('headerSearchPath', 'c', 'cxx').map((path) => posix.join(targetPath, path)),
                            compilerFlags: { c: [...compilerFlags('c', c, dump.cLanguageStandard), ...deployment], cxx: [...compilerFlags('cxx', [...c, ...cxx], dump.cxxLanguageStandard), ...deployment] },
                            importer: { flags: importer, inputs: [...inputs, ...headerInputs(searchPathsOf(importer))] },
                            isSymlink: declaredPath !== targetPath,
                            hasCMakeLists: headerRoot !== undefined && files.includes(posix.join(targetPath, 'CMakeLists.txt')),
                            hasOwnProject: suite || (target.type !== 'test' && target.name !== dump.name),
                            suite: suite ? { gated: usages.some(([used]) => used === BENCHMARK_PLUGIN) } : undefined,
                            shaders,
                            host: Record.toEntries(FRAMEWORK_HOSTS).find(([framework]) => frameworks.has(framework))?.[1],
                            product: hasBenchmarks || target.type !== 'executable' ? undefined : products.findLast(({ targets: members, executable }) => executable && members.includes(target.name))?.name,
                            plist: files.find((entry) => entry === posix.join(targetPath, 'Info.plist')),
                            entitlements: files.filter((entry) => entry === posix.join(targetPath, `${target.name}.entitlements`)),
                            targetDependencies: Array.dedupe(references.filter(Struct.get('local')).map(Struct.get('used'))),
                            productDependencies: references.filter(({ local }) => !local),
                            installed: [...(declaredPath === targetPath ? [] : [declaredPath]), ...links.map(Struct.get('entry'))].map((path) => join(workspaceRoot, path)),
                            inputs: [
                                ...inputs,
                                NxWorkspace.fileset(targetPath, '**/*'),
                                ...(target.resources.some(({ path }) => extname(path) === '.md') ? [] : [`!${NxWorkspace.fileset(targetPath, '**/*.md')}`]),
                                ...excludedPaths.flatMap((row) => [`!${NxWorkspace.fileset(row)}`, `!${NxWorkspace.fileset(row, '**/*')}`]),
                                ...implementations.map((entry) => `!${NxWorkspace.fileset(entry)}`),
                                ...headerInputs(searchPaths),
                                ...reads.flat(),
                                ...links.map(({ real }) => NxWorkspace.fileset(real)),
                                ...(target.type === 'plugin' ? [{ runtime: 'cmake --version; bash --version; jq --version; clang --version' }] : []),
                                ...(usages.length > 0 ? [NxWorkspace.fileset(folder, '.config/{metal.cfg,xcode/xcode.xcconfig}')] : []),
                                ...(shaders.length > 0 ? [{ runtime: `xcrun --sdk ${SDK} metal --version | head -n 1` }] : []),
                                ...pkgConfig.map(quoteShellArg).map((library) => ({ runtime: `pkg-config --modversion ${library} && pkg-config --cflags --libs ${library}` })),
                            ],
                        };
                    }),
                    UNBOUNDED,
                );
                const remotes = dump.dependencies.flatMap(({ sourceControl }) => sourceControl.flatMap(({ location: { remote }, requirement: { range } }) => remote.map(({ urlString }) => ({ url: urlString, ranges: range })))).filter(({ url }) => !isAbsolute(url));
                return {
                    file,
                    name: dump.name,
                    dynamicManifest: dynamicManifest || dump.targets.some(({ pluginUsages }) => pluginUsages !== null && pluginUsages.length > 0),
                    hasBenchmarks,
                    hasRemoteDependencies: remotes.length > 0,
                    deploymentArguments: deploymentArguments(hostTriple, version),
                    products: products.map((product) => ({ ...product, isPublished: publishedGlobs.some((glob) => Glob.match(glob, posix.join(binPath(scratchPath(cacheRoot, folder), 'Release'), product.name))) })),
                    targets,
                    requirements: remotes.flatMap(({ url, ranges }) => ranges.filter(({ lowerBound, upperBound }) => [SemVer.bumpMajor, SemVer.bumpMinor].some((bump) => SemVer.equals(upperBound, bump(SemVer.release(lowerBound))))).map(({ lowerBound }) => ({ package: folder, url, from: SemVer.format(lowerBound) }))),
                    ...packageLocation(folder, dump),
                    inputs: [...inputs, ...maps.map(manifestInput)],
                    listings: [...maps, ...listings],
                    sources: [...manifest.map(escapeGlob), ...targets.filter(({ type }) => type === 'plugin').map(({ path }) => posix.join(escapeGlob(path), '**/*.swift'))],
                };
            }),
        };
    }),
} as const;

type SwiftPackage = Effect.Success<ReturnType<Effect.Success<ReturnType<typeof SwiftPackage.open>>['read']>>;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SwiftPackage };
