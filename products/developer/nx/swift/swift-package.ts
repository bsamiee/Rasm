import { readFileSync } from 'node:fs';
import { delimiter, extname, isAbsolute, join, posix, resolve } from 'node:path';
import { platform } from 'node:process';
import { pathToFileURL } from 'node:url';
import { escapeGlob } from '@nx/devkit';
import { isCI, quoteShellArg } from '@nx/devkit/internal';
import { Includes } from '@rasm/compilation/includes';
import { CMakeLists } from '@rasm/nx-cpp/cmake-lists';
import { NxError } from '@rasm/nx/errors';
import { Plugin } from '@rasm/nx/plugin';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Config, Duration, Effect, FileSystem, Function, Glob, Option, Record, Result, Schema, SemVer, Struct } from 'effect';
import { multiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import which from 'which';
import { runDeveloperTool } from '#/run-developer-tool';
import { Xcconfig } from '#/xcconfig';

// --- [VALUES] --------------------------------------------------------------------------

const CLANG_LANGUAGES = {
    c: { extensions: ['.c'], language: 'c', flags: [] },
    'objective-c': { extensions: ['.m'], language: 'c', flags: ['-fobjc-arc', '-fmodules'] },
    'c++': { extensions: ['.C', '.cc', '.cp', '.cpp', '.cxx', '.c++', '.cppm', '.ixx'], language: 'cxx', flags: [] },
    'objective-c++': { extensions: ['.mm'], language: 'cxx', flags: ['-fobjc-arc'] },
} as const;
const CLANG_EXTENSIONS: ReadonlySet<string> = new Set(Record.values(CLANG_LANGUAGES).flatMap(({ extensions }) => extensions));

const BENCHMARK_PLUGIN = 'BenchmarkPlugin';
const BUILD_CACHING = { flag: '--enable-build-caching', text: '6.5', rank: 6005 } as const;
const DEFAULT_SOURCE_DIRS = ['Sources', 'Source', 'src', 'srcs'] as const;
const FIXED_MODULE_TYPES: Record.ReadonlyRecord<string, 'SystemLibraryTarget' | 'PluginTarget' | 'BinaryTarget'> = { system: 'SystemLibraryTarget', plugin: 'PluginTarget', binary: 'BinaryTarget' };
const FRAMEWORK_HOSTS = { Metal: 'metal', MetalFX: 'metal', Vision: 'vision' } as const;
const GENERATORS = new Set(['InterfaceDigestPlugin', 'MetalShaderPlugin', 'PresetsPlugin']);
const PLUGIN_PATHS = { native: 'libs/cpp', digest: '.config/cmake/digest.cmake', package: '.config/cmake/package.cmake', policy: '.config/metal.cfg', textures: '.config/metal-textures', xcode: '.config/xcode/xcode.xcconfig' };
const SETTING_TOOLS = ['swift', 'c', 'cxx', 'linker'] as const;
const SPECIAL_DIRS: Record.ReadonlyRecord<string, string> = { test: 'Tests', plugin: 'Plugins' };
const UNBOUNDED = { concurrency: 'unbounded' } as const;

const COMPILER_RELEASE = /Swift version (?<major>\d+)\.(?<minor>\d+)/v;
const LITERAL_PATH = /"(?<path>(?:[^\n"\/\\]+\/)+[^\n"\/\\]+|[^\s"\/\\]+\.\w+)"/gv;
const STANDARD_FLAG = /^--?std=/v;
const TOOLS_RELEASE = /^\u{FEFF}?\/\/\s*swift-tools-version:\s*(?<major>\d+)\.(?<minor>\d+)/v;

const SELECTED_DEVELOPER_FOLDER = '/var/db/xcode_select_link';
const TOOLCHAIN_ENVIRONMENT = ['DEVELOPER_DIR', 'TOOLCHAINS', 'EXTERNAL_TOOLCHAINS_DIR'] as const;
const PLATFORMS = Option.toArray(NxWorkspace.platform(Xcconfig.sdk));
const IS_SUPPORTED = PLATFORMS.some((system) => system === platform);
const TIME_LIMIT = Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_SWIFT_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600), Config.map(Duration.seconds));

// --- [TYPES] ---------------------------------------------------------------------------

type SwiftPackage = Effect.Success<ReturnType<Effect.Success<ReturnType<typeof open>>['read']>>;

const PlatformVersions = NxWorkspace.listOf(Schema.Struct({ platformName: Schema.String, version: Schema.String }));
const ProductDependency = Schema.TupleWithRest(Schema.Tuple([Schema.String, Schema.NullOr(Schema.String)]), [Schema.Unknown]).pipe(Schema.optionalKey);
const SettingValue = Schema.Struct({ value: Schema.String }).pipe(Schema.encodeKeys({ value: '_0' }), Schema.optionalKey);
const Strings = NxWorkspace.listOf(Schema.String);
const TargetDependency = Schema.TupleWithRest(Schema.Tuple([Schema.String, Schema.Unknown]), [Schema.Unknown]).pipe(Schema.optionalKey);

const RemoteDependency = Schema.Struct({
    identity: Schema.String,
    location: Schema.Struct({ remote: NxWorkspace.listOf(Schema.Struct({ urlString: Schema.String })) }),
    requirement: Schema.Struct({ range: NxWorkspace.listOf(Schema.Struct({ lowerBound: Schema.SemVerFromString, upperBound: Schema.SemVerFromString })), exact: NxWorkspace.listOf(Schema.SemVerFromString) }),
});

const Settings = NxWorkspace.listOf(
    Schema.Struct({
        tool: Schema.String,
        condition: Schema.Struct({ config: Schema.optionalKey(Schema.String), platformNames: Strings }).pipe(Schema.optionalKey),
        kind: Schema.Struct({ ...Struct.Record(['define', 'headerSearchPath', 'linkedFramework'], SettingValue), unsafeFlags: Schema.Struct({ value: Strings }).pipe(Schema.encodeKeys({ value: '_0' }), Schema.optionalKey), defaults: Schema.Struct({}).pipe(Schema.optionalKey) }),
    }),
);

const Dumped = Schema.fromJsonString(
    Schema.Struct({
        name: Schema.String,
        defaultSettings: Settings,
        platforms: PlatformVersions,
        ...Struct.Record(['cLanguageStandard', 'cxxLanguageStandard', 'pkgConfig'], Schema.NonEmptyString.pipe(Schema.NullOr, Schema.optionalKey)),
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
                explicitSettings: Schema.Struct(Struct.Record(SETTING_TOOLS, Schema.Boolean)).pipe(Schema.optionalKey),
                dependencies: Schema.Array(Schema.Struct({ byName: TargetDependency, target: TargetDependency, product: ProductDependency })),
                pluginUsages: Schema.Struct({ plugin: ProductDependency }).pipe(Schema.Array, Schema.NullOr, Schema.withDecodingDefaultKey(Effect.succeed(null))),
            }),
        ),
    }),
);

const PublishedFiles = Schema.fromJsonString(Schema.Struct({ files: Strings }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePlatforms = Schema.decodeEffect(Schema.Struct({ platforms: PlatformVersions }).pipe(Schema.fromJsonString));
const decodeRemotes = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ dependencies: Schema.Array(Schema.Struct({ sourceControl: NxWorkspace.listOf(RemoteDependency) })) })));
const decodeTargetInfo = Schema.decodeEffect(Schema.Struct({ compilerVersion: Schema.NonEmptyString, paths: Schema.Struct({ runtimeResourcePath: Schema.NonEmptyString }), target: Schema.Struct({ unversionedTriple: Schema.NonEmptyString }) }).pipe(Schema.fromJsonString));

const binPath = (scratch: string, configuration: 'Debug' | 'Release') => posix.join(scratch, 'out', 'Products', configuration);
const contains = (folder: string, file: string) => NxWorkspace.isContained(posix.relative(folder, file));
const deploymentArguments = (hostTriple: Option.Option<string>, version: Option.Option<string>) => Option.toArray(Option.all([hostTriple.pipe(Option.filter((triple) => triple.endsWith('-apple-macosx') || triple.endsWith('-apple-macos'))), version])).flatMap(([host, minimum]) => ['--triple', `${host}${minimum}`]);
const macOSVersion = ({ platforms }: { readonly platforms: typeof PlatformVersions.Type }) => Array.findFirst(platforms, ({ platformName }) => platformName === 'macos').pipe(Option.map(Struct.get('version')));
const manifestCache = (dynamic: boolean) => (dynamic ? ['--manifest-cache', 'none'] : []);
const parseRelease = (pattern: RegExp) => (text: string) => Option.fromNullishOr(pattern.exec(text)?.groups).pipe(Option.map(({ major, minor }) => ({ text: `${major}.${minor}`, rank: Number(major) * 1000 + Number(minor) })));
const scratchPath = (cacheRoot: string, folder: string) => posix.join(cacheRoot, 'swiftpm', folder, '.build');
const shader = (file: string) => extname(file) === '.metal';
const shaderInput = (path: string) => shader(path) || Includes.header(path);

const compilerFlags = (language: 'c' | 'cxx', flags: readonly string[], fallback?: string | null) => {
    const standard = flags.findLastIndex((flag) => STANDARD_FLAG.test(flag) && flag.includes('++') === (language === 'cxx'));
    return [...flags.filter((flag, index) => index === standard || !STANDARD_FLAG.test(flag)), ...(standard === -1 ? Array.fromNullishOr(fallback).map((name) => `-std=${name}`) : [])];
};

const inspectToolchain = Effect.gen(function* () {
    const fs = yield* FileSystem.FileSystem;
    const selection = yield* Config.all(Record.map(Struct.Record(TOOLCHAIN_ENVIRONMENT, Config.NonEmptyString), (read, name) => Config.option(read(name))));
    const read = (argv: Array.NonEmptyReadonlyArray<string>) => Effect.map(runDeveloperTool(argv), ({ stdout }) => stdout.trim());
    const developer = Effect.firstSuccessOf([Effect.fromOption(selection.DEVELOPER_DIR), fs.readLink(SELECTED_DEVELOPER_FOLDER), read(['xcode-select', '--print-path'])]).pipe(Effect.tap(fs.access));
    const swift = Effect.promise(() => which('swift', { nothrow: true })).pipe(Effect.flatMap(Effect.fromNullishOr));
    const release = Effect.map(developer, (developerFolder) => join(developerFolder, '..', 'version.plist'));
    const { markers, frontend } = IS_SUPPORTED ? { markers: [release], frontend: ['xcrun', '--sdk', Xcconfig.sdk, 'swift-frontend'] as const } : { markers: Array.empty<typeof release>(), frontend: ['swift-frontend'] as const };
    const toolchainPaths = yield* Effect.all([...markers, swift], UNBOUNDED).pipe(Effect.orElseSucceed(Array.empty<string>));
    const targetInfo = yield* Effect.option(toolchainPaths.length === 0 ? Effect.fail(undefined) : Effect.flatMap(read([...frontend, '-print-target-info']), decodeTargetInfo));
    const installedPaths = Array.dedupe([...toolchainPaths, ...Option.toArray(targetInfo).map(({ paths }) => join(paths.runtimeResourcePath, '..', '..', 'bin', 'swift'))]);
    const version = Option.map(targetInfo, Struct.get('compilerVersion'));
    return { installed: installedPaths, executables: ['swift', frontend[0]], compiler: Option.flatMap(version, parseRelease(COMPILER_RELEASE)), hostTriple: Option.map(targetInfo, ({ target }) => target.unversionedTriple) };
}).pipe(Effect.cachedWithTTL(Duration.zero), Effect.runSync);

const withTimeLimit =
    (subject: string) =>
    <A, E, R>(effect: Effect.Effect<A, E, R>) =>
        Effect.flatMap(TIME_LIMIT, (duration) => Effect.timeoutOrElse(effect, { duration, orElse: () => NxError.of({ _tag: 'Refused', detail: `timed out after ${Duration.format(duration)}, NX_SWIFT_PROJECT_GRAPH_TIMEOUT sets the limit in seconds` }, subject) }));

const nativeModules = (includes: Includes, folders: readonly string[], targets: readonly string[]) => {
    const { real, absolute, present, directory, links, moduleMap, children } = includes;
    const cIncludes = Includes.byPath((folder) => [...includes.environmentPaths(folder, 'C_INCLUDE_PATH'), ...includes.environmentPaths(folder, 'OBJC_INCLUDE_PATH')]);
    const translationUnits = (files: readonly string[]) =>
        Record.values(Array.groupBy(files.filter(shader), real))
            .map(([first]) => first)
            .toSorted();
    const boundaries = (paths: readonly string[]) => new Set([...new Set(paths.map(real))].flatMap(NxWorkspace.ancestorsOrSelf));
    const packageRoots = boundaries(['.', ...folders]);
    const targetRoots = boundaries(targets);
    const scoped = (folder: string, shared: string) => NxWorkspace.isWorkspacePath(folder) && !packageRoots.has(real(folder)) && !targetRoots.has(real(folder)) && !contains(real(folder), real(shared));
    const missing = (lookups: Iterable<string>, trees: readonly string[] = []) => {
        const watched = new Set([...targets, ...trees]);
        const covered = Includes.byPath((folder) => NxWorkspace.ancestorsOrSelf(folder).some((parent) => watched.has(parent)));
        return Array.filter(lookups, (path) => NxWorkspace.isWorkspacePath(path) && !covered(posix.dirname(path)) && !present(path));
    };
    const physical = (paths: readonly string[]) => {
        const files = [...new Set(paths)].toSorted();
        const pairs = files.flatMap((path) => {
            const destination = real(path);
            const outside = !NxWorkspace.isWorkspacePath(destination);
            return path === destination && !outside ? [] : [{ path, real: destination, ...(outside && present(destination) && { hash: Plugin.installedFileHash(absolute(destination)) }) }];
        });
        const workspace = Array.dedupe([...files.map((path) => includes.resolve('.', path)), ...pairs.map(Struct.get('real'))].filter(NxWorkspace.isWorkspacePath));
        const installed = Array.dedupe(pairs.flatMap((pair) => [absolute(pair.path), absolute(pair.real)]));
        const nodes = pairs.length === 0 ? [] : [Plugin.external('swift-links', pairs)];
        return { inputs: workspace.filter(present).map((file) => NxWorkspace.fileset(file)), installed, nodes, workspace };
    };
    const trace = (sources: readonly string[], search: readonly string[]) =>
        includes.trace(
            sources,
            search.map((path) => ({ option: '-I', path })),
        );
    const files = (folder: string) => (packageRoots.has(real(folder)) ? children(folder) : includes.files(folder));
    const listing = Includes.byPath((folder) => {
        const directories = packageRoots.has(real(folder)) ? [folder] : includes.directories(folder);
        const omitted = directories.filter((dir) => present(posix.join(dir, 'CMakeCache.txt')));
        const selected = directories.filter((dir) => !omitted.some((root) => contains(root, dir)));
        return { files: selected.flatMap(children), links: selected.flatMap(links).filter(directory) };
    });
    const visible = Includes.byPath((folder) => files(folder).filter((path) => !/(?:^|\/)\./v.test(posix.relative(folder, path))));
    const inventory = Includes.byPath((shared) => {
        const roots = new Map([['${native_include_root}', absolute(shared)]]);
        return Includes.byPath((folder) => {
            const sources = visible(folder);
            const manifests = sources.filter((file) => posix.basename(file) === CMakeLists.filename);
            const file = posix.join(folder, CMakeLists.filename);
            const cmake = manifests.includes(file);
            const declared = cmake ? new CMakeLists({ file, text: readFileSync(absolute(file), 'utf-8') }).sources(roots) : undefined;
            const paths = (names: readonly string[]) => Array.dedupe(names.map((name) => includes.resolve(folder, name)));
            const explicit = paths(declared?.files ?? []);
            const bases = paths(declared?.bases ?? []);
            const globs = new Set(paths((declared?.recursive ?? []).filter((path) => posix.basename(path) === '*.metal').map(posix.dirname)));
            const nested = new Set((cmake ? manifests : []).filter((path) => path !== file).map(posix.dirname));
            const retained = Includes.byPath((dir) => {
                const parents = NxWorkspace.ancestorsOrSelf(dir);
                const local = !parents.some((path) => nested.has(path));
                const recursive = parents.some((path) => globs.has(path));
                return (path: string) => local || (recursive && shader(path)) || explicit.includes(path);
            });
            const candidates = Array.dedupe([...sources, ...explicit.filter(present)].filter(shaderInput));
            const members = nested.size === 0 ? candidates : candidates.filter((path) => retained(posix.dirname(path))(path));
            return { cmake, manifests, explicit, bases, members, candidates };
        });
    });
    return { real, absolute, physical, present, directory, children, files, visible, listing, links, trace, moduleMap, inventory, translationUnits, contains, scoped, missing, cIncludes };
};

const open = Effect.fnUntraced(function* ({ workspaceRoot, cacheRoot }: Record.ReadonlyRecord<'workspaceRoot' | 'cacheRoot', string>, manifests: readonly string[]) {
    const fs = yield* FileSystem.FileSystem;
    const { installed, executables, compiler, hostTriple } = yield* inspectToolchain.pipe(withTimeLimit(workspaceRoot));
    const includes = new Includes({ root: workspaceRoot });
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
    const dumps = yield* Plugin.answers(workspaceRoot, {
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
    const read = Effect.fnUntraced(function* (file: string) {
        const {
            inputs: { folder, dynamicManifest, maps, environment, sources },
            refusals,
            result,
        } = yield* Effect.fromNullishOr(byFile.get(file));
        yield* Effect.forEach(refusals, Effect.fail, { discard: true });
        yield* Effect.fromResult(result);
        const dump = yield* Effect.flatMap(Effect.fromNullishOr(dumps.get(file)), Effect.fromResult);
        const rootMap = posix.join(folder, 'module.modulemap');
        const system = dump.targets.length === 0 && includes.present(rootMap);
        const declarations: typeof dump.targets = system ? [{ name: dump.name, type: 'system', path: '.', pkgConfig: dump.pkgConfig ?? null, dependencies: [], settings: [], resources: [], exclude: [], pluginUsages: null }] : dump.targets;
        const names = new Set(declarations.map(Struct.get('name')));
        const plugins = new Set(dump.targets.filter(({ type }) => type === 'plugin').map(Struct.get('name')));
        const manifest = Array.fromNullishOr(NxWorkspace.findManifest(pathToFileURL(join(workspaceRoot, file)).href))
            .map((manifestPath) => NxWorkspace.relativize(workspaceRoot, manifestPath))
            .filter(NxWorkspace.isContained);
        const publishedGlobs = (yield* Effect.forEach(manifest, (manifestPath) => Effect.map(NxWorkspace.decodeFile(PublishedFiles, manifestPath, { root: workspaceRoot }), ({ files }) => files.map((entry) => Glob.make(posix.join(posix.dirname(manifestPath), entry)))))).flat();
        const single = dump.targets.filter(({ type }) => type === 'regular' || type === 'executable').length === 1;
        const version = macOSVersion(dump);
        const deployment = Option.toArray(version).map((minimum) => `-mmacosx-version-min=${minimum}`);
        const searchPathsOf = (flags: readonly string[]) => Array.dedupe(Includes.search(flags).flatMap(({ option, path }) => (option === '-I' ? [path] : [])));
        const headerInputs = (paths: readonly string[]) => paths.filter(NxWorkspace.isWorkspacePath).map((dir) => NxWorkspace.fileset(dir, '**/*.{h,hh,hpp,hxx,inl,ipp,modulemap,apinotes,tpp}'));
        const hasBenchmarks = dump.targets.some(({ pluginUsages }) => pluginUsages?.some(({ plugin }) => plugin?.[0] === BENCHMARK_PLUGIN));
        const manifestInput = (pattern: string) => posix.join('{workspaceRoot}', pattern);
        const inputs = [...Array.difference(sources, maps).map(manifestInput), NxWorkspace.fileset(folder, '.swiftpm/configuration/*.json'), ...environment.map((env) => ({ env }))];
        const defaults = Array.groupBy(dump.defaultSettings, Struct.get('tool'));
        const targetFolders = declarations.map((target) => {
            const special = SPECIAL_DIRS[target.type];
            const candidates = special === undefined ? [...DEFAULT_SOURCE_DIRS.map((dir) => `${dir}/${target.name}`), ...(single ? DEFAULT_SOURCE_DIRS : [])] : [`${special}/${target.name}`, special];
            const path = target.path ?? candidates.find((candidate) => includes.directory(includes.resolve(folder, candidate))) ?? candidates[0] ?? '';
            const declaredPath = NxWorkspace.normalizeRoot(includes.resolve(folder, path));
            const real = includes.real(declaredPath);
            return { ...target, declaredPath, spelling: `${folder}/${path}`, targetPath: NxWorkspace.isWorkspacePath(real) ? real : declaredPath };
        });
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
            Effect.fnUntraced(function* ({ targetPath, declaredPath, spelling, ...target }, index) {
                const files = (folderFiles[index] ?? []).toSorted();
                const isUnder = (paths: readonly string[]) => {
                    const roots = paths.map((path) => includes.resolve(targetPath, path));
                    return (entry: string) => roots.some((root) => contains(root, entry));
                };
                const excludes = isUnder(target.exclude);
                const resources = isUnder(target.resources.map(Struct.get('path')));
                const selected = target.sources === null || target.sources === undefined ? Function.constTrue : isUnder(target.sources);
                const compiled = files.filter((entry) => selected(entry) && !excludes(entry) && !resources(entry));
                const clang = !compiled.some((entry) => extname(entry) === '.swift') && compiled.some((entry) => CLANG_EXTENSIONS.has(extname(entry)));
                const module = Record.get(FIXED_MODULE_TYPES, target.type).pipe(Option.getOrElse(() => (clang ? ('ClangTarget' as const) : ('SwiftTarget' as const))));
                const headerRoots: Partial<Record<typeof module, string>> = { SystemLibraryTarget: targetPath, ClangTarget: includes.resolve(targetPath, target.publicHeadersPath ?? 'include') };
                const headerRoot = headerRoots[module];
                const settings = [...target.settings.flatMap((row) => (row.kind.defaults === undefined ? [row] : (defaults[row.tool] ?? []))), ...SETTING_TOOLS.flatMap((tool) => ((target.explicitSettings?.[tool] ?? target.settings.some((row) => row.tool === tool)) ? [] : (defaults[tool] ?? [])))];
                const conditions = new Set(settings.flatMap(({ tool, condition, kind: { define } }) => (tool === 'swift' && condition === undefined ? Array.fromNullishOr(define?.value) : [])));
                const active = settings.filter(({ condition: { config = 'debug', platformNames = [] } = {} }) => config === 'debug' && (platformNames.length === 0 || platformNames.includes('macos')));
                const flagsOf = (language: 'c' | 'cxx' | 'swift') => {
                    const options = active
                        .filter(({ tool }) => tool === language)
                        .flatMap(({ kind: { define, headerSearchPath, unsafeFlags } }) => [...Array.fromNullishOr(define).map(({ value }) => `-D${value}`), ...Array.fromNullishOr(headerSearchPath).map(({ value }) => `-I${includes.absolute(includes.resolve(targetPath, value))}`), ...(unsafeFlags?.value ?? [])]);
                    const flags = language === 'swift' ? options.filter((_, position) => options[position - 1] === '-Xcc') : options;
                    return Includes.options(flags).flatMap(({ search, path, args }) => (search === '-I' && path !== undefined && path !== '' ? [`-I${includes.resolve(folder, path)}`] : args));
                };
                const c = flagsOf('c');
                const cxx = flagsOf('cxx');
                const importer = flagsOf('swift');
                const searchPaths = searchPathsOf([...c, ...cxx]);
                const usages = (target.pluginUsages ?? []).flatMap(({ plugin }) => Array.fromNullishOr(plugin));
                const references = target.dependencies.flatMap(({ byName, target: sibling, product }) => [...Array.fromNullishOr(byName ?? sibling).map(([used]) => ({ used, owner: null, local: names.has(used) })), ...Array.fromNullishOr(product).map(([used, owner]) => ({ used, owner, local: false }))]);
                const pluginUsages = usages.map(([used, owner]) => ({ used, owner, local: owner === null && plugins.has(used) }));
                const frameworks = new Set(settings.flatMap(({ tool, kind: { linkedFramework } }) => (tool === 'linker' ? Array.fromNullishOr(linkedFramework?.value) : [])));
                const attached = GENERATORS.has(target.name) ? Record.values(PLUGIN_PATHS) : [];
                const pluginSources = target.type === 'plugin' ? compiled.filter((entry) => extname(entry) === '.swift') : [];
                const texts = yield* Effect.forEach(pluginSources, (entry) => fs.readFileString(includes.absolute(entry)), UNBOUNDED);
                const literals = texts.flatMap((text) =>
                    text
                        .matchAll(LITERAL_PATH)
                        .flatMap(({ groups }) => Array.fromNullishOr(groups?.['path']))
                        .toArray(),
                );
                const atRoot = Array.dedupe(literals.map((path) => includes.resolve(folder, path))).filter((path) => NxWorkspace.isWorkspacePath(path) && !path.split('/').includes('.cache') && !attached.includes(posix.relative(folder, path)));
                const independent = (base: string) => targetFolders.every((other) => !contains(other.targetPath, base) && !contains(base, other.targetPath));
                const reads = atRoot.flatMap((path) => {
                    const tree = includes.directory(path) && independent(path) && independent(includes.real(path));
                    return includes.present(path) || tree ? [{ path, input: NxWorkspace.fileset(path, ...(tree ? ['**/*'] : [])) }] : [];
                });
                const links = Array.dedupe([...files.filter(resources), ...target.resources.map(({ path }) => posix.join(targetPath, path)), ...reads.map(Struct.get('path'))]).filter((entry) => entry !== includes.real(entry));
                const native = active.filter(({ tool }) => tool === 'c' || tool === 'cxx');
                const search = Array.flatMapNullishOr(native, ({ kind }) => kind.headerSearchPath?.value);
                const traversed = [spelling, ...[...Array.fromNullishOr(target.publicHeadersPath), ...search].map((path) => `${targetPath}/${path}`)].filter((path) => path.split('/').includes('..'));
                const excludedPaths = target.exclude.map((row) => includes.resolve(targetPath, row)).filter((path) => headerRoot === undefined || !NxWorkspace.isContained(posix.relative(headerRoot, path)) || (extname(path) !== '' && !Includes.headers.has(extname(path))));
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
                    headerSearchPaths: search.map((path) => includes.resolve(targetPath, path)),
                    conditions,
                    pluginUsages,
                    implicit: system,
                    literals: atRoot,
                    links,
                    path: targetPath,
                    sources: compiled,
                    headerRoot,
                    files,
                    preprocessorDefinitions: Array.flatMapNullishOr(native, ({ kind }) => kind.define?.value).map((value) => `-D${value}`),
                    compilerFlags: { c: [...compilerFlags('c', c, dump.cLanguageStandard), ...deployment], cxx: [...compilerFlags('cxx', [...c, ...cxx], dump.cxxLanguageStandard), ...deployment] },
                    importer: { flags: importer, inputs: [...inputs, ...headerInputs(searchPathsOf(importer))] },
                    isSymlink: declaredPath !== targetPath,
                    hasCMakeLists: headerRoot !== undefined && files.includes(posix.join(targetPath, 'CMakeLists.txt')),
                    hasOwnProject: suite || (target.type !== 'test' && target.name !== dump.name),
                    suite: suite ? { gated: usages.some(([used]) => used === BENCHMARK_PLUGIN) } : undefined,
                    shaders,
                    declared: compiled.filter((entry) => !inMetal(entry)),
                    host: Record.toEntries(FRAMEWORK_HOSTS).find(([framework]) => frameworks.has(framework))?.[1],
                    product: hasBenchmarks || target.type !== 'executable' ? undefined : products.findLast(({ targets: members, executable }) => executable && members.includes(target.name))?.name,
                    plist: files.find((entry) => entry === posix.join(targetPath, 'Info.plist')),
                    entitlements: files.filter((entry) => entry === posix.join(targetPath, `${target.name}.entitlements`)),
                    targetDependencies: Array.dedupe(references.filter(Struct.get('local')).map(Struct.get('used'))),
                    productDependencies: references.filter(({ local }) => !local),
                    installed: [...(declaredPath === targetPath ? [] : [declaredPath]), ...links, ...traversed].map(includes.absolute),
                    inputs: [
                        ...inputs,
                        NxWorkspace.fileset(targetPath, '**/*'),
                        ...(target.resources.some(({ path }) => extname(path) === '.md') ? [] : [`!${NxWorkspace.fileset(targetPath, '**/*.md')}`]),
                        ...excludedPaths.flatMap((row) => [`!${NxWorkspace.fileset(row)}`, `!${NxWorkspace.fileset(row, '**/*')}`]),
                        ...implementations.map((entry) => `!${NxWorkspace.fileset(entry)}`),
                        ...headerInputs(searchPaths),
                        ...reads.map(Struct.get('input')),
                        ...(shaders.length > 0 ? [{ runtime: `xcrun --sdk ${Xcconfig.sdk} metal --version | head -n 1` }] : []),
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
            dynamicManifest,
            hasBenchmarks,
            hasRemoteDependencies: remotes.length > 0,
            deploymentArguments: deploymentArguments(hostTriple, version),
            products: products.map((product) => ({ ...product, isPublished: publishedGlobs.some((glob) => Glob.match(glob, posix.join(binPath(scratchPath(cacheRoot, folder), 'Release'), product.name))) })),
            targets,
            requirements: remotes.flatMap(({ url, ranges }) => ranges.filter(({ lowerBound, upperBound }) => [SemVer.bumpMajor, SemVer.bumpMinor].some((bump) => SemVer.equals(upperBound, bump(SemVer.release(lowerBound))))).map(({ lowerBound }) => ({ package: folder, url, from: SemVer.format(lowerBound) }))),
            folder,
            localDependencies: dump.dependencies.flatMap(({ fileSystem = [] }) => fileSystem.map(({ identity, path, nameForTargetDependencyResolutionOnly }) => ({ key: (nameForTargetDependencyResolutionOnly ?? identity).toLowerCase(), path }))),
            inputs: [...inputs, ...maps.map(manifestInput)],
            listings: [escapeGlob(rootMap), ...maps, ...listings, ...targets.flatMap(({ literals }) => literals.flatMap((path) => [escapeGlob(path), posix.join(escapeGlob(path), '**/*')]))],
            sources: [...manifest.map(escapeGlob), ...targets.filter(({ type }) => type === 'plugin').map(({ path }) => posix.join(escapeGlob(path), '**/*.swift'))],
        };
    });
    type Local = Effect.Success<ReturnType<typeof read>>;
    const link = <P extends Pick<Local, 'folder' | 'localDependencies' | 'products'> & { readonly targets: readonly Local['targets'][number][] }>(packages: readonly P[]) => {
        type Member = P['targets'][number];
        const folders = new Map(packages.map((local) => [resolve(workspaceRoot, local.folder), local] as const));
        const packageAt = (folder: string) => Array.fromNullishOr(folders.get(resolve(workspaceRoot, folder)));

        const providers = (local: P, name: string | null = null) => {
            const requested = name?.toLowerCase();
            return local.localDependencies.flatMap(({ key, path }) => (requested === undefined || requested === key ? packageAt(path) : []));
        };
        const closureOf = Function.memoize((local: P) => Traversal.from([local], providers));
        const named = Function.memoize((local: P) => new Map<string, Member>(local.targets.map((target) => [target.name, target])));
        const members = (local: P, names: readonly string[]) => Array.flatMapNullishOr(names, (name) => named(local).get(name));
        const products = Function.memoize((local: P) => new Map(local.products.map(({ name, targets }) => [name, members(local, targets)])));
        const productTargets = (local: P, names: readonly string[]) => names.flatMap((name) => products(local).get(name) ?? []);
        const rows = packages.flatMap((local) => {
            const through = ({ used, owner }: { readonly used: string; readonly owner: string | null }) => providers(local, owner).flatMap((provider) => productTargets(provider, [used]));
            const implicit = providers(local).flatMap((provider) => [...named(provider).values()].filter(Struct.get('implicit')));
            return [...named(local).values()].map((target) => {
                const direct = [...new Set([...members(local, target.targetDependencies), ...implicit, ...target.productDependencies.flatMap(through)])];
                const plugins = target.pluginUsages.flatMap((usage) => (usage.local ? members(local, [usage.used]) : through(usage))).filter(({ type }) => type === 'plugin');
                return { local, target, direct, plugins };
            });
        });
        const index = new Map(rows.map((row) => [row.target, row]));
        const direct = (target: Member) => index.get(target)?.direct ?? [];
        const links = rows.flatMap((row) => [...row.direct, ...row.plugins].map((to) => ({ from: row.target, to })));
        const { postOrder } = Traversal(
            rows.map(Struct.get('target')),
            rows.flatMap((row) => row.direct.map((dependency) => [row.target, dependency] as const)),
        );
        const owner = (member: Member) => Option.getOrThrow(Option.fromUndefinedOr(index.get(member)?.local));
        const native = nativeModules(
            includes,
            packages.map(Struct.get('folder')),
            rows.map(({ target }) => target.path),
        );
        const nativeRoot = (module: Member) => posix.join(owner(module).folder, PLUGIN_PATHS.native);
        const nativeModule = (target: Member) => target.headerRoot !== undefined;
        const dependenciesOf = Function.memoize((target: Member) => postOrder([target], 'outgoing', true));
        const metal = (target: Member) => [posix.join(target.path, 'Metal')].filter(native.directory);
        const libraries = rows.flatMap(({ local, target, plugins }) =>
            plugins
                .filter((plugin) => target.moduleType === 'SwiftTarget' && plugin.name === 'MetalShaderPlugin')
                .map((plugin) => {
                    const packageRoot = owner(plugin).folder;
                    const shared = nativeRoot(plugin);
                    const inventory = native.inventory(shared);
                    const recursive = dependenciesOf(target);
                    const imported = recursive.filter((module) => module.moduleType === 'SwiftTarget' && module.conditions.has('METAL_SHADER_LIBRARY'));
                    const inherited = new Set(imported.flatMap(direct).filter(nativeModule));
                    const linked = direct(target).filter((module) => nativeModule(module) && !inherited.has(module));
                    const localMetal = metal(target);
                    const declared = target.declared.filter((file) => shaderInput(file) && native.present(file));
                    const declaredUnits = declared.filter(shader);
                    const localSources = localMetal.flatMap(native.visible);
                    const localUnits = [...localSources.filter(shader), ...declaredUnits];
                    const units = native.translationUnits([...localUnits, ...linked.flatMap((module) => inventory(module.path).members)]);
                    const generates = plugins.slice(0, plugins.indexOf(plugin)).some(({ name }) => !GENERATORS.has(name));
                    const active = units.length > 0 || generates;
                    const selected = active ? [...linked, ...inherited] : linked;
                    const roots = new Set([...selected, ...(active ? selected.flatMap(dependenciesOf).filter(nativeModule) : [])]);
                    const owned = [...roots].map((module) => {
                        const collection = inventory(module.path);
                        const maps = active ? Array.dedupe([module.path, ...Array.fromNullishOr(module.headerRoot)]).map(native.moduleMap) : [];
                        const excluded = new Set(maps.flatMap(Struct.get('excluded')));
                        const seeds = active
                            ? collection.members
                                  .filter((file) => extname(file) === '.h')
                                  .map(native.real)
                                  .filter((file) => !excluded.has(file))
                            : [];
                        return { ...collection, module, maps, seeds };
                    });

                    // --- [SEARCH_ORDER]

                    const parents = [...declaredUnits, ...declared.filter(Includes.header)].map(posix.dirname);
                    const headerRoots = owned.flatMap(({ module, cmake }) => (cmake && contains(native.real(shared), native.real(module.path)) ? [] : Array.fromNullishOr(module.headerRoot)));
                    const swift = active ? recursive.filter((module) => module.moduleType === 'SwiftTarget') : [];
                    const clang = [...roots].filter(({ moduleType }) => moduleType === 'ClangTarget');
                    const bases = owned.flatMap(Struct.get('bases'));
                    const search = [...clang.flatMap(Struct.get('headerSearchPaths')), ...bases.filter(native.directory), ...[shared].filter(native.directory)];
                    const imports = swift
                        .filter((module) => metal(module).length > 0)
                        .flatMap(direct)
                        .filter(nativeModule);
                    const support = new Set([...imports, ...imports.flatMap(dependenciesOf)]).difference(roots);
                    const remaining = recursive.filter((module) => support.has(module)).flatMap(({ headerRoot }) => Array.fromNullishOr(headerRoot));
                    const includePaths = Array.dedupe([...localMetal, ...parents, ...headerRoots, ...swift.flatMap(metal), ...search, ...remaining]);
                    const configs = Array.dedupe([local.folder, packageRoot].map((folder) => posix.join(folder, PLUGIN_PATHS.policy)));
                    const policy = configs.find(native.present);
                    const textures = posix.join(packageRoot, PLUGIN_PATHS.textures);
                    const configuration = localSources.filter((file) => extname(file) === '.cfg');
                    const pkgConfig = Array.dedupe([...roots].filter(({ moduleType }) => moduleType === 'SystemLibraryTarget').flatMap(Struct.get('pkgConfig')));
                    const options = [...Array.dedupe(clang.flatMap(Struct.get('preprocessorDefinitions'))), ...configuration.map((file) => `@${file}`)];

                    // --- [INPUTS]

                    const maps = owned.flatMap(Struct.get('maps')).map(Struct.get('path'));
                    const seeds = [...new Set(owned.flatMap(Struct.get('seeds')))].toSorted();
                    const buildFiles = owned.flatMap(Struct.get('manifests'));
                    const scoped = (active ? includePaths : localMetal).filter((folder) => native.scoped(folder, shared));
                    const scans = [native.trace(units, includePaths), native.trace(seeds, Array.dedupe([...headerRoots, ...search, ...remaining, ...native.cIncludes(local.folder)]))];
                    const reached = scans.flatMap(Struct.get('files'));
                    const lookups = [...new Set(scans.flatMap((scan) => [...scan.lookups]))];
                    const candidates = scoped.flatMap(native.visible).filter(shaderInput);
                    const inputs = [...new Set([...configuration, ...Array.fromNullishOr(policy), ...maps.filter(native.present), ...buildFiles, ...declared, ...owned.flatMap(Struct.get('candidates')), ...candidates, ...reached, ...scans.flatMap(({ assets }) => [...assets])])];
                    const files = [...new Set([...inputs, ...inputs.map(native.real), ...scans.flatMap(Struct.get('spellings'))])];
                    const directories = active ? Array.dedupe([...scoped, ...bases, textures]) : scoped;
                    const optional = [...configs, ...maps, ...owned.flatMap(Struct.get('explicit'))];
                    const metadata = [...maps, ...buildFiles, ...reached];
                    const discovery = [...new Set([...metadata, ...metadata.filter(native.present).map(native.real)])];
                    const trees = [...new Set([...directories, ...directories.map(native.real)].filter((folder) => native.scoped(folder, shared)))];
                    const listings = [...trees.map((folder) => posix.join(escapeGlob(folder), '**/*')), ...optional.filter(NxWorkspace.isWorkspacePath).map(escapeGlob), ...native.missing(lookups, trees).map(escapeGlob)];
                    const lookThrough = active ? [...headerRoots, ...remaining].flatMap(native.links) : [];
                    const watched = [...inputs, ...directories, ...includePaths, ...optional].filter((file) => file !== native.real(file) || !NxWorkspace.isWorkspacePath(file));
                    const metalFolders = [target, ...swift].map(({ path }) => posix.join(path, 'Metal'));
                    const tracked = [...new Set([...watched, ...watched.map(native.real), ...lookThrough, ...scans.flatMap((scan) => [...scan.links]), ...lookups.filter((file) => !NxWorkspace.isWorkspacePath(file)), ...bases, shared, ...metalFolders, textures].map(native.absolute))];
                    return { target, plugin, recursive, units, localUnits, includes: includePaths, options, pkgConfig, policy, textures, scoped, seeds, files, discovery, listings, installed: tracked, active };
                }),
        );
        return { packageFolders: new Set(folders.keys()), packageAt, providers, closureOf, members, productTargets, rows, links, direct, dependenciesOf, owner, native, nativeRoot, libraries };
    };
    return {
        available: installed.length > 0,
        installed: [...(IS_SUPPORTED ? [SELECTED_DEVELOPER_FOLDER] : []), ...installed],
        executables,
        manifests: supported.map(Struct.get('file')),
        sources: manifests.flatMap((file) => manifestInputs(file).sources),
        environment: [...TOOLCHAIN_ENVIRONMENT, ...manifests.flatMap((file) => manifestInputs(file).environment)],
        warnings: entries.flatMap(Struct.get('refusals')).map(Struct.get('message')),
        read,
        link,
    };
});

const SwiftPackage = {
    open,
    paths: PLUGIN_PATHS,
    platforms: PLATFORMS,
    isSupported: IS_SUPPORTED,
    toolchainInputs: [{ runtime: `xcrun --sdk ${Xcconfig.sdk} swift-frontend -print-target-info | plutil -extract compilerVersion raw - && xcrun --sdk ${Xcconfig.sdk} --show-sdk-build-version && uname -sm` }, { env: 'TOOLCHAINS' }, { env: 'EXTERNAL_TOOLCHAINS_DIR' }],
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
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SwiftPackage };
