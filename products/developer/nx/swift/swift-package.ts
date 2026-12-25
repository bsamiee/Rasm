import { delimiter, extname, isAbsolute, join, posix, resolve } from 'node:path';
import { platform } from 'node:process';
import { pathToFileURL } from 'node:url';
import { escapeGlob } from '@nx/devkit';
import { isCI } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import type { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Config, Duration, Effect, FileSystem, Glob, Option, Record, Result, Schema, SemVer, Struct, UndefinedOr } from 'effect';
import { multiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import which from 'which';
import { runDeveloperTool } from '#/run-developer-tool';

// --- [VALUES] --------------------------------------------------------------------------

const DEFAULT_SOURCE_DIRS = ['Sources', 'Source', 'src', 'srcs'] as const;
const SPECIAL_DIRS: Record.ReadonlyRecord<string, string> = { test: 'Tests', plugin: 'Plugins' };
const FIXED_MODULE_TYPES: Record.ReadonlyRecord<string, 'SystemLibraryTarget' | 'PluginTarget' | 'BinaryTarget'> = { system: 'SystemLibraryTarget', plugin: 'PluginTarget', binary: 'BinaryTarget' };
const FRAMEWORK_HOSTS = { Metal: 'metal', MetalFX: 'metal', Vision: 'vision' } as const;
const CLANG_LANGUAGES = [
    { extensions: ['.c'], language: 'c', flags: [] },
    { extensions: ['.m'], language: 'c', flags: ['-fobjc-arc', '-fmodules'] },
    { extensions: ['.C', '.cc', '.cp', '.cpp', '.cxx', '.c++', '.cppm', '.ixx'], language: 'cxx', flags: [] },
    { extensions: ['.mm'], language: 'cxx', flags: ['-fobjc-arc', '-fmodules', '-fno-cxx-modules'] },
] as const;
const CLANG_EXTENSIONS: ReadonlySet<string> = new Set(CLANG_LANGUAGES.flatMap(({ extensions }) => extensions));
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
const TIME_LIMIT = Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_SWIFT_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600), Config.map(Duration.seconds));

// --- [TYPES] ---------------------------------------------------------------------------

interface Inferring extends Pick<Plugin['Context'], 'workspaceRoot' | 'cacheRoot'> {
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
const Dumped = Schema.fromJsonString(
    Schema.Struct({
        name: Schema.String,
        defaultSettings: Settings,
        platforms: NxWorkspace.listOf(Schema.Struct({ platformName: Schema.String, version: Schema.String })),
        ...Struct.Record(['cLanguageStandard', 'cxxLanguageStandard'], Schema.NonEmptyString.pipe(Schema.NullOr, Schema.optionalKey)),
        products: Schema.Array(Schema.Struct({ name: Schema.String, targets: Schema.Array(Schema.String), type: Schema.Struct({ executable: Schema.optionalKey(Schema.Null), library: Schema.optionalKey(Schema.Tuple([Schema.Literals(['automatic', 'static', 'dynamic'])])) }) })),
        dependencies: Schema.Array(Schema.Struct({ fileSystem: Schema.Struct({ identity: Schema.String, path: Schema.String, nameForTargetDependencyResolutionOnly: Schema.optionalKey(Schema.String) }).pipe(Schema.Array, Schema.optionalKey), sourceControl: NxWorkspace.listOf(RemoteDependency) })),
        targets: Schema.Array(
            Schema.Struct({
                name: Schema.String,
                type: Schema.String,
                ...Struct.Record(['path', 'pkgConfig', 'publicHeadersPath'], Schema.String.pipe(Schema.NullOr, Schema.optionalKey)),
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
const decodeTargetInfo = Schema.decodeEffect(Schema.Struct({ compilerVersion: Schema.NonEmptyString, paths: Schema.Struct({ runtimeResourcePath: Schema.NonEmptyString }) }).pipe(Schema.fromJsonString));
const PublishedFiles = Schema.fromJsonString(Schema.Struct({ files: Strings }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseRelease = (pattern: RegExp) => (text: string) => Option.fromNullishOr(pattern.exec(text)?.groups).pipe(Option.map(({ major, minor }) => ({ text: `${major}.${minor}`, rank: Number(major) * 1000 + Number(minor) })));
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
    const release = Effect.map(developer, (at) => join(at, '..', 'version.plist'));
    const { markers, frontend } = PLATFORMS.some((system) => system === platform) ? { markers: [release], frontend: ['xcrun', '--sdk', SDK, 'swift-frontend'] as const } : { markers: Array.empty<typeof release>(), frontend: ['swift-frontend'] as const };
    const located = yield* Effect.all([...markers, swift], UNBOUNDED).pipe(Effect.orElseSucceed(Array.empty<string>));
    const selected = yield* Effect.option(located.length === 0 ? Effect.fail(undefined) : Effect.flatMap(read([...frontend, '-print-target-info']), decodeTargetInfo));
    const installed = Array.dedupe([...located, ...Option.toArray(selected).map(({ paths }) => join(paths.runtimeResourcePath, '..', '..', 'bin', 'swift'))]);
    const version = Option.map(selected, Struct.get('compilerVersion'));
    return { installed, executables: ['swift', frontend[0]], compiler: Option.flatMap(version, parseRelease(COMPILER_RELEASE)) };
}).pipe(Effect.cachedWithTTL(Duration.zero), Effect.runSync);

const findBinPath = (scratch: string, configuration: 'Debug' | 'Release') => posix.join(scratch, 'out', 'Products', configuration);
const manifestGlobs = (file: string) => [escapeGlob(file), posix.join(escapeGlob(posix.dirname(file)), 'Package@swift-*.swift')];
const scratchAt = (cacheRoot: string, folder: string) => posix.join(cacheRoot, 'swiftpm', folder, '.build');
const SwiftPackage = {
    environment: TOOLCHAIN_ENVIRONMENT,
    platforms: PLATFORMS,
    buildCaching: BUILD_CACHING.flag,
    clang: { sources: CLANG_LANGUAGES, extensions: CLANG_EXTENSIONS },
    home: { variable: 'HOME', links: ['Library/Caches/org.swift.swiftpm'], copies: ['Library/org.swift.swiftpm/configuration/*.json'] },
    manifestGlobs,
    scratch: scratchAt,
    remoteDependencies: (folder: string, { cwd, scratch }: { readonly cwd: string; readonly scratch: string }) =>
        runDeveloperTool(['swift', 'package', '--package-path', folder, '--scratch-path', scratch, 'dump-package'], { cwd }).pipe(
            Effect.flatMap(({ stdout }) => decodeRemotes(stdout)),
            Effect.map(({ dependencies }) => dependencies.flatMap(Struct.get('sourceControl'))),
        ),
    products: findBinPath,
    open: Effect.fnUntraced(function* ({ workspaceRoot, cacheRoot, answers }: Inferring, manifests: readonly string[]) {
        const fs = yield* FileSystem.FileSystem;
        const { installed, executables, compiler } = yield* inspectToolchain.pipe(withTimeLimit(workspaceRoot));
        const texts = new Map(yield* Effect.forEach(installed.length === 0 ? [] : manifests, (file) => Effect.map(Effect.result(fs.readFileString(resolve(workspaceRoot, file))), (text) => [file, text] as const), UNBOUNDED));
        const refusals = new Map(
            texts.entries().map(([file, text]) => {
                const required = [...Option.toArray(Option.flatMap(Result.getSuccess(text), parseRelease(TOOLS_RELEASE))).map((held) => ({ ...held, subject: 'swift-tools-version' })), { ...BUILD_CACHING, subject: `swift build ${BUILD_CACHING.flag}` }];
                return [
                    file,
                    Option.toArray(compiler).flatMap((running) => required.filter(({ rank }) => rank > running.rank).map(({ subject, text: wanted }) => NxError.of({ _tag: 'Unsupported', expected: `Swift ${wanted} for ${subject}`, actual: `Swift ${running.text} of ${TOOLCHAIN_ENVIRONMENT.join(', ')}` }, file))),
                ] as const;
            }),
        );
        const supported = [...refusals].flatMap(([file, refused]) => (refused.length === 0 ? [file] : []));
        const dumps = yield* answers({
            name: NxWorkspace.readPackageManifest(import.meta.url).name,
            key: installed.join(delimiter),
            schema: Dumped,
            files: supported.filter((file) => Option.exists(Option.fromUndefinedOr(texts.get(file)), Result.isSuccess)),
            tracks: (_, file) => ({ sources: manifestGlobs(file), installed, environment: TOOLCHAIN_ENVIRONMENT, executables }),
            answer: (stale) =>
                Effect.forEach(
                    stale,
                    (file) => {
                        const folder = posix.dirname(file);
                        return runDeveloperTool(['swift', 'package', '--package-path', folder, '--scratch-path', scratchAt(cacheRoot, folder), '--experimental-skip-acquiring-lock', 'dump-package'], { cwd: workspaceRoot }).pipe(
                            Effect.flatMap(({ stdout }) => Schema.decodeEffect(Dumped)(stdout)),
                            withTimeLimit(file),
                            Effect.result,
                            Effect.map((dumped) => [file, dumped] as const),
                        );
                    },
                    UNBOUNDED,
                ).pipe(Effect.map(Record.fromEntries)),
        });
        const realPath = (at: string) =>
            fs.realPath(join(workspaceRoot, at)).pipe(
                Effect.map((real) => Option.getOrElse(Option.liftPredicate(NxWorkspace.relativize(workspaceRoot, real), NxWorkspace.isWorkspacePath), () => at)),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(at)),
            );
        return {
            available: installed.length > 0,
            installed: [...(PLATFORMS.some((system) => system === platform) ? [SELECTED_DEVELOPER_FOLDER] : []), ...installed],
            executables,
            manifests: supported,
            warnings: [...refusals.values()].flat().map(Struct.get('message')),
            read: Effect.fnUntraced(function* (file: string) {
                const folder = posix.dirname(file);
                yield* Effect.forEach(refusals.get(file) ?? [], Effect.fail, { discard: true });
                yield* Effect.flatMap(Effect.fromNullishOr(texts.get(file)), Effect.fromResult);
                const dumped = yield* Effect.flatMap(Effect.fromNullishOr(dumps.get(file)), Effect.fromResult);
                const names = new Set(dumped.targets.map(Struct.get('name')));
                const plugins = new Set(dumped.targets.filter(({ type }) => type === 'plugin').map(Struct.get('name')));
                const manifest = Array.fromNullishOr(NxWorkspace.findManifest(pathToFileURL(join(workspaceRoot, file)).href))
                    .map((at) => NxWorkspace.relativize(workspaceRoot, at))
                    .filter(NxWorkspace.isContained);
                const published = (yield* Effect.forEach(manifest, (at) => Effect.map(NxWorkspace.decodeFile(PublishedFiles, at, { root: workspaceRoot }), ({ files }) => files.map((entry) => Glob.make(posix.join(posix.dirname(at), entry)))))).flat();
                const single = dumped.targets.filter(({ type }) => type === 'regular' || type === 'executable').length === 1;
                const deployment = dumped.platforms.filter(({ platformName }) => platformName === 'macos').map(({ version }) => `-mmacosx-version-min=${version}`);
                const standards = { c: dumped.cLanguageStandard, cxx: dumped.cxxLanguageStandard };
                const benchmarks = dumped.targets.some(({ pluginUsages }) => pluginUsages?.some(({ plugin }) => plugin?.[0] === BENCHMARK_PLUGIN));
                const inputs = ['Package.swift', 'Package@swift-*.swift', '.swiftpm/configuration/*.json'].map((entry) => NxWorkspace.fileset(folder, entry));
                const located = yield* Effect.forEach(
                    dumped.targets,
                    Effect.fnUntraced(function* (target) {
                        const special = SPECIAL_DIRS[target.type];
                        const candidates = special === undefined ? [...DEFAULT_SOURCE_DIRS.map((dir) => `${dir}/${target.name}`), ...(single ? DEFAULT_SOURCE_DIRS : [])] : [`${special}/${target.name}`, special];
                        const path = target.path ?? Option.getOrElse(yield* Effect.findFirst(candidates, (candidate) => fs.exists(resolve(workspaceRoot, folder, candidate))), () => candidates[0] ?? '');
                        const stated = NxWorkspace.normalizeRoot(posix.join(folder, path));
                        return { ...target, stated, at: yield* realPath(stated) };
                    }),
                    UNBOUNDED,
                );
                const listings = located.map(({ at }) => posix.join(escapeGlob(at), '**/*'));
                const listed = yield* Effect.tryPromise({ try: () => (listings.length === 0 ? Promise.resolve([]) : multiGlobWithWorkspaceContext(workspaceRoot, listings)), catch: NxError.from({ _tag: 'Unavailable' }, 'Swift package sources') });
                const explicit = new Set(dumped.products.filter(({ type }) => 'executable' in type).flatMap(Struct.get('targets')));
                const implicit = dumped.targets.filter(({ type, name }) => type === 'executable' && !explicit.has(name)).map(({ name }) => ({ name, targets: [name], type: { executable: null } }));
                const products = [...dumped.products, ...implicit].map(({ name, targets: members, type }: (typeof dumped.products)[number]) => {
                    const executable = 'executable' in type;
                    const dynamic = type.library?.[0] === 'dynamic';
                    return { name, targets: members, executable, dynamic, binaries: [...(executable ? [name] : []), ...(dynamic ? [`lib${name}.dylib`] : [])] };
                });
                const targets = yield* Effect.forEach(
                    located,
                    Effect.fnUntraced(function* ({ at, stated, ...target }, index) {
                        const files = (listed[index] ?? []).toSorted();
                        const under = (paths: readonly string[]) => (entry: string) => paths.some((path) => NxWorkspace.isContained(posix.relative(posix.join(at, path), entry)));
                        const excludes = under(target.exclude);
                        const sources = files.filter((entry) => !excludes(entry));
                        const clang = !sources.some((entry) => extname(entry) === '.swift') && sources.some((entry) => CLANG_EXTENSIONS.has(extname(entry)));
                        const module = Record.get(FIXED_MODULE_TYPES, target.type).pipe(Option.getOrElse(() => (clang ? ('ClangTarget' as const) : ('SwiftTarget' as const))));
                        const headerRoots: Partial<Record<typeof module, string>> = { SystemLibraryTarget: at, ClangTarget: posix.join(at, target.publicHeadersPath ?? 'include') };
                        const headerRoot = headerRoots[module];
                        const settings = Record.values(Record.union(Array.groupBy(dumped.defaultSettings, Struct.get('tool')), Array.groupBy(target.settings, Struct.get('tool')), (base, own) => own.flatMap((row) => (row.kind.defaults === undefined ? [row] : base))))
                            .flat()
                            .filter(({ kind }) => kind.defaults === undefined);
                        const active = settings.filter(({ condition: { config = 'debug', platformNames = [] } = {} }) => config === 'debug' && (platformNames.length === 0 || platformNames.includes('macos')));
                        const searchPaths = active.flatMap(({ kind: { headerSearchPath } }) => Array.fromNullishOr(headerSearchPath).map(({ value }) => posix.join(at, value)));
                        const flagsOf = (language: keyof typeof standards) => {
                            const flags = active
                                .filter(({ tool }) => tool === language)
                                .flatMap(({ kind: { define, headerSearchPath, unsafeFlags } }) => [...Array.fromNullishOr(define).map(({ value }) => `-D${value}`), ...Array.fromNullishOr(headerSearchPath).map(({ value }) => `-I${posix.join(at, value)}`), ...(unsafeFlags?.value ?? [])]);
                            const standard = flags.findLast((flag) => STANDARD_FLAG.test(flag)) ?? UndefinedOr.map(standards[language] ?? undefined, (standardName) => `-std=${standardName}`);
                            return { plain: flags.filter((flag) => !STANDARD_FLAG.test(flag)), standard: Array.fromNullishOr(standard) };
                        };
                        const c = flagsOf('c');
                        const cxx = flagsOf('cxx');
                        const usages = (target.pluginUsages ?? []).flatMap(({ plugin }) => Array.fromNullishOr(plugin));
                        const references = [
                            ...target.dependencies.flatMap(({ byName, target: sibling, product }) => [...Array.fromNullishOr(byName ?? sibling).map(([used]) => ({ used, owner: null, local: names.has(used) })), ...Array.fromNullishOr(product).map(([used, owner]) => ({ used, owner, local: false }))]),
                            ...usages.map(([used, owner]) => ({ used, owner, local: owner === null && plugins.has(used) })),
                        ];
                        const linked = new Set(settings.flatMap(({ tool, kind: { linkedFramework } }) => (tool === 'linker' ? Array.fromNullishOr(linkedFramework?.value) : [])));
                        const literals = yield* Effect.forEach(
                            target.type === 'plugin' ? sources.filter((entry) => extname(entry) === '.swift') : [],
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
                        const reads = yield* Effect.filter(
                            Array.dedupe(literals.flat()),
                            (path) =>
                                Effect.map(
                                    Effect.option(fs.stat(resolve(workspaceRoot, path))),
                                    Option.exists((found) => found.type === 'File'),
                                ),
                            UNBOUNDED,
                        );
                        const links = (yield* Effect.forEach(files.filter(under(target.resources.map(Struct.get('path')))), (entry) => Effect.map(realPath(entry), (real) => ({ entry, real })), UNBOUNDED)).filter(({ entry, real }) => entry !== real);
                        const excluded = (usages.length === 0 ? target.exclude : []).map((row) => posix.join(at, row)).filter((path) => headerRoot === undefined || !NxWorkspace.isContained(posix.relative(headerRoot, path)));
                        const pkgConfig = target.pkgConfig?.match(/\S+/gv) ?? [];
                        const suite = benchmarks && target.type === 'executable';
                        return {
                            name: target.name,
                            type: target.type,
                            moduleType: module,
                            pkgConfig,
                            searchPaths,
                            at,
                            sources: sources.map((entry) => posix.relative(at, entry)),
                            headerRoot,
                            headers: headerRoot === undefined ? [] : files.filter((entry) => NxWorkspace.isContained(posix.relative(headerRoot, entry))),
                            compilerFlags: { c: [...c.plain, ...c.standard, ...deployment], cxx: [...c.plain, ...cxx.plain, ...cxx.standard, ...deployment] },
                            linked: stated !== at,
                            cmake: headerRoot !== undefined && files.includes(posix.join(at, 'CMakeLists.txt')),
                            separate: suite || (!benchmarks && target.type !== 'test' && target.name !== dumped.name),
                            suite: suite ? { gated: usages.some(([used]) => used === BENCHMARK_PLUGIN) } : undefined,
                            shaders: files.some((entry) => extname(entry) === '.metal'),
                            host: Record.toEntries(FRAMEWORK_HOSTS).find(([framework]) => linked.has(framework))?.[1],
                            product: benchmarks || target.type !== 'executable' ? undefined : products.findLast(({ targets: members, executable }) => executable && members.includes(target.name))?.name,
                            plist: files.find((entry) => entry === posix.join(at, 'Info.plist')),
                            entitlements: files.filter((entry) => entry === posix.join(at, `${target.name}.entitlements`)),
                            targetDependencies: Array.dedupe(references.filter(Struct.get('local')).map(Struct.get('used'))),
                            productDependencies: references.filter(({ local }) => !local),
                            installed: [...(stated === at ? [] : [stated]), ...links.map(Struct.get('entry'))].map((held) => join(workspaceRoot, held)),
                            inputs: [
                                ...inputs,
                                NxWorkspace.fileset(at, '**/*'),
                                ...(target.resources.some(({ path }) => extname(path) === '.md') ? [] : [`!${NxWorkspace.fileset(at, '**/*.md')}`]),
                                ...excluded.flatMap((row) => [`!${NxWorkspace.fileset(row)}`, `!${NxWorkspace.fileset(row, '**/*')}`]),
                                ...searchPaths.filter(NxWorkspace.isWorkspacePath).map((dir) => NxWorkspace.fileset(dir, '**/*.{h,hh,hpp,hxx,inl,ipp,modulemap,apinotes,tpp}')),
                                ...[...reads, ...links.map(Struct.get('real'))].map((path) => NxWorkspace.fileset(path)),
                                ...(files.some((entry) => extname(entry) === '.metal') ? [{ runtime: 'xcrun --sdk macosx metal --version | head -n 1' }] : []),
                                ...pkgConfig.map((library) => ({ runtime: `pkg-config --modversion ${library} && pkg-config --cflags --libs ${library}` })),
                            ],
                        };
                    }),
                    UNBOUNDED,
                );
                const remotes = dumped.dependencies.flatMap(({ sourceControl }) => sourceControl.flatMap(({ location: { remote }, requirement: { range } }) => remote.map(({ urlString }) => ({ url: urlString, ranges: range })))).filter(({ url }) => !isAbsolute(url));
                const decoded = {
                    file,
                    folder,
                    name: dumped.name,
                    benchmarks,
                    remote: remotes.length > 0,
                    products: products.map((product) => ({ ...product, shipped: published.some((glob) => Glob.match(glob, posix.join(findBinPath(scratchAt(cacheRoot, folder), 'Release'), product.name))) })),
                    targets,
                    requirements: remotes.flatMap(({ url, ranges }) => ranges.filter(({ lowerBound, upperBound }) => [SemVer.bumpMajor, SemVer.bumpMinor].some((bump) => SemVer.equals(upperBound, bump(SemVer.release(lowerBound))))).map(({ lowerBound }) => ({ package: folder, url, from: SemVer.format(lowerBound) }))),
                    localDependencies: dumped.dependencies.flatMap(({ fileSystem = [] }) => fileSystem.map(({ identity, path, nameForTargetDependencyResolutionOnly }) => ({ key: (nameForTargetDependencyResolutionOnly ?? identity).toLowerCase(), path }))),
                    inputs,
                    sources: [...manifestGlobs(file), ...manifest.map(escapeGlob), ...targets.filter(({ type }) => type === 'plugin').map(({ at }) => posix.join(escapeGlob(at), '**/*.swift'))],
                };
                return { decoded, listings };
            }),
        };
    }),
} as const;

type SwiftPackage = Effect.Success<ReturnType<Effect.Success<ReturnType<typeof SwiftPackage.open>>['read']>>['decoded'];

// --- [EXPORTS] -------------------------------------------------------------------------

export { SwiftPackage };
