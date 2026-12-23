import { dirname, extname, join, posix, relative, resolve } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { hashFile, hashObject, isCI } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Xcconfig } from '@rasm/nx/xcconfig';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Clock, Config, Duration, Effect, FileSystem, Option, Record, Schema, String, Struct, UndefinedOr } from 'effect';
import { hashMultiGlobWithWorkspaceContext, multiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import which from 'which';
import { runSanitized } from '#/run-sanitized';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_SOURCE_DIRS = ['Sources', 'Source', 'src', 'srcs'] as const;
const SPECIAL_DIRS: Record.ReadonlyRecord<string, string> = { test: 'Tests', plugin: 'Plugins' };
const FIXED_MODULE_TYPES: Record.ReadonlyRecord<string, 'SystemLibraryTarget' | 'PluginTarget' | 'BinaryTarget'> = { system: 'SystemLibraryTarget', plugin: 'PluginTarget', binary: 'BinaryTarget' };
const C_FAMILY_EXTENSIONS = new Set(['.c', '.m', '.mm', '.C', '.cc', '.cp', '.cpp', '.cxx', '.c++', '.cppm', '.ixx']);
const COMPILER_RELEASE = /Swift version (?<major>\d+)\.(?<minor>\d+)/v;
const TOOLS_RELEASE = /^\/\/ ?swift-tools-version: ?(?<major>\d+)\.(?<minor>\d+)/v;
const BUILD_CACHING = { subject: 'swift build --enable-build-caching', text: '6.5', rank: 6005 } as const;
const TOOLCHAIN_ENVIRONMENT = ['DEVELOPER_DIR', 'TOOLCHAINS', 'EXTERNAL_TOOLCHAINS_DIR'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Strings = Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));
const SettingValue = Schema.Struct({ value: Schema.String }).pipe(Schema.encodeKeys({ value: '_0' }), Schema.optionalKey);
const DependencyTuple = Schema.TupleWithRest(Schema.Tuple([Schema.String, Schema.Unknown]), [Schema.Unknown]);
const Setting = Schema.Struct({
    tool: Schema.String,
    condition: Schema.Struct({ config: Schema.optionalKey(Schema.String), platformNames: Strings }).pipe(Schema.optionalKey),
    kind: Schema.Struct({ ...Struct.Record(['define', 'headerSearchPath', 'linkedFramework'], SettingValue), unsafeFlags: Schema.Struct({ value: Strings }).pipe(Schema.encodeKeys({ value: '_0' }), Schema.optionalKey), defaults: Schema.Struct({}).pipe(Schema.optionalKey) }),
});
const Settings = Schema.Array(Setting);
const Dumped = Schema.Struct({
    name: Schema.String,
    defaultSettings: Settings.pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    platforms: Schema.Array(Schema.Struct({ platformName: Schema.String, version: Schema.String })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    ...Struct.Record(['cLanguageStandard', 'cxxLanguageStandard'], Schema.NonEmptyString.pipe(Schema.NullOr, Schema.optionalKey)),
    products: Schema.Array(Schema.Struct({ name: Schema.String, targets: Schema.Array(Schema.String), type: Schema.Struct({ executable: Schema.optionalKey(Schema.Null), library: Schema.optionalKey(Schema.Tuple([Schema.Literals(['automatic', 'static', 'dynamic'])])) }) })),
    dependencies: Schema.Array(
        Schema.Struct({
            fileSystem: Schema.Struct({ identity: Schema.String, path: Schema.String, nameForTargetDependencyResolutionOnly: Schema.optionalKey(Schema.String) }).pipe(Schema.Array, Schema.optionalKey),
            sourceControl: Schema.Struct({
                location: Schema.Struct({ remote: Schema.Struct({ urlString: Schema.String }).pipe(Schema.Array, Schema.optionalKey) }),
                requirement: Schema.Struct({ range: Schema.Struct({ lowerBound: Schema.SemVerFromString, upperBound: Schema.SemVerFromString }).pipe(Schema.Array, Schema.optionalKey) }).pipe(Schema.optionalKey),
            }).pipe(Schema.Array, Schema.optionalKey),
        }),
    ),
    targets: Schema.Array(
        Schema.Struct({
            name: Schema.String,
            type: Schema.String,
            ...Struct.Record(['path', 'pkgConfig', 'publicHeadersPath'], Schema.String.pipe(Schema.NullOr, Schema.optionalKey)),
            exclude: Strings,
            resources: Schema.Array(Schema.Struct({ path: Schema.String })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
            settings: Settings,
            dependencies: Schema.Array(Schema.Struct({ byName: Schema.optionalKey(DependencyTuple), target: Schema.optionalKey(DependencyTuple), product: Schema.TupleWithRest(Schema.Tuple([Schema.String, Schema.NullOr(Schema.String)]), [Schema.Unknown]).pipe(Schema.optionalKey) })),
            pluginUsages: Schema.Struct({ plugin: Schema.TupleWithRest(Schema.Tuple([Schema.String, Schema.NullOr(Schema.String)]), [Schema.Unknown]).pipe(Schema.optionalKey) }).pipe(Schema.Array, Schema.NullOr, Schema.withDecodingDefaultKey(Effect.succeed(null))),
        }),
    ),
}).pipe(Schema.fromJsonString);
const decodeDumped = Schema.decodeEffect(Dumped);
const decodeTargetInfo = Schema.decodeEffect(Schema.Struct({ compilerVersion: Schema.NonEmptyString }).pipe(Schema.fromJsonString));

class NewerToolsError extends Schema.TaggedError<NewerToolsError, { readonly brand: unique symbol }>()('NewerToolsError', { message: Schema.String }) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const released = (pattern: RegExp) => (text: string) => Option.fromNullishOr(pattern.exec(text)?.groups).pipe(Option.map(({ major, minor }) => ({ text: `${major}.${minor}`, rank: Number(major) * 1000 + Number(minor) })));

const resolveTargetPath = Effect.fnUntraced(function* (workspaceRoot: string, folder: string, target: { readonly name: string; readonly type: string; readonly path?: string | null }, singleRegular: boolean) {
    const fs = yield* FileSystem.FileSystem;
    const special = SPECIAL_DIRS[target.type];
    const candidates: Array.NonEmptyReadonlyArray<string> = special === undefined ? [`Sources/${target.name}`, ...DEFAULT_SOURCE_DIRS.slice(1).map((dir) => `${dir}/${target.name}`), ...(singleRegular ? DEFAULT_SOURCE_DIRS : [])] : [`${special}/${target.name}`, special];
    return target.path ?? (yield* Effect.findFirst(candidates, (candidate) => fs.exists(resolve(workspaceRoot, folder, candidate))).pipe(Effect.map(Option.getOrElse(() => candidates[0]))));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const buildCache = Effect.fnUntraced(function* (workspaceRoot: string) {
    const xcconfig = yield* Config.option(Config.NonEmptyString('XCODE_XCCONFIG_FILE'));
    const limit = yield* Option.match(xcconfig, { onNone: () => Effect.succeedNone, onSome: (at) => Xcconfig.setting(workspaceRoot, at, 'COMPILATION_CACHE_LIMIT_SIZE') });
    return (casPath: string) => ['--enable-build-caching', '--build-cache-path', casPath, ...Option.toArray(limit).flatMap((size) => ['--build-cache-size-limit', size]), '--enable-build-cache-prefix-mapping'];
});

const scratch = (cacheRoot: string) => (folder: string) => join(cacheRoot, 'swiftpm', folder, '.build');
const manifestSources = (file: string) => [escapeGlob(file), join(escapeGlob(dirname(file)), 'Package@swift-*.swift')];

const toolchain = Effect.gen(function* () {
    const fs = yield* FileSystem.FileSystem;
    const selection = yield* Config.all(Record.map(Struct.Record(TOOLCHAIN_ENVIRONMENT, Config.NonEmptyString), (read, name) => Config.option(read(name))));
    const [developer, swift, selected, compilerVersion] = yield* Effect.all(
        [
            Effect.firstSuccessOf([Effect.fromOption(selection.DEVELOPER_DIR), fs.readLink('/var/db/xcode_select_link'), Effect.map(runSanitized(['xcode-select', '--print-path']), ({ stdout }) => stdout.trim())]).pipe(Effect.tap(fs.access), Effect.option),
            Effect.tryPromise({ try: () => which('swift', { nothrow: true }), catch: (cause) => new Cause.UnknownError(cause, 'Failed to locate swift') }).pipe(Effect.flatMap(Effect.fromNullishOr), Effect.option),
            Effect.map(runSanitized(['xcrun', '--sdk', 'macosx', '--find', 'swift']), ({ stdout }) => stdout.trim()).pipe(
                Effect.filterOrFail(String.isNonEmpty, () => new Cause.NoSuchElementError('xcrun returned empty swift path')),
                Effect.tap(fs.access),
                Effect.option,
            ),
            runSanitized(['xcrun', '--sdk', 'macosx', 'swift-frontend', '-print-target-info']).pipe(
                Effect.flatMap(({ stdout }) => decodeTargetInfo(stdout)),
                Effect.map(Struct.get('compilerVersion')),
                Effect.option,
            ),
        ],
        { concurrency: 'unbounded' },
    );
    const installed = Option.match(Option.all([developer, swift]), { onNone: Array.empty<string>, onSome: ([dev, bin]) => Array.dedupe([join(dev, '..', 'version.plist'), bin, ...Option.toArray(selected)]) });
    return { developer, installed, compiler: Option.flatMap(compilerVersion, released(COMPILER_RELEASE)), stamp: hashObject([...installed.map((at) => [at, hashFile(at)]), ['compilerVersion', Option.getOrNull(compilerVersion)], ...Record.toEntries(Record.map(selection, Option.getOrNull))]) };
});

const SwiftPackage = {
    environment: TOOLCHAIN_ENVIRONMENT,
    cacheRoot: Config.NonEmptyString('CACHE_DIR'),
    scratch,
    manifestSources,
    products: (scratchDir: string, configuration: 'Debug' | 'Release') => join(scratchDir, 'out', 'Products', configuration),
    traited: (scratchDir: string, traits: readonly string[]) => Array.match(traits, { onEmpty: () => ({ scratch: scratchDir, flags: Array.empty<string>() }), onNonEmpty: (enabled) => ({ scratch: `${scratchDir}-${enabled.join('-')}`, flags: ['--traits', enabled.join(',')] }) }),
    buildCache,
    NewerToolsError,
    open: Effect.fnUntraced(function* ({ workspaceRoot, manifests, cacheRoot }: { readonly workspaceRoot: string; readonly manifests: readonly string[]; readonly cacheRoot: string }) {
        const limit = yield* Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_SWIFT_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600), Config.map(Duration.seconds));
        const deadline = (yield* Clock.monotonicTimeNanos) + Duration.toNanosUnsafe(limit);
        const expired = (file: string) => NxError.of({ _tag: 'Refused', detail: `timed out after ${Duration.format(limit)}, NX_SWIFT_PROJECT_GRAPH_TIMEOUT sets the limit in seconds` }, file);
        const [{ developer, installed, compiler, stamp }, sources] = yield* Effect.all([toolchain, Effect.tryPromise({ try: () => hashMultiGlobWithWorkspaceContext(workspaceRoot, manifests.map(manifestSources)), catch: (cause) => new Cause.UnknownError(cause, 'Failed to hash Swift package manifests') })], {
            concurrency: 'unbounded',
        }).pipe(Effect.timeoutOrElse({ duration: limit, orElse: () => expired(workspaceRoot) }));
        const sourceHashes = new Map(Array.zip(manifests, sources));
        const scratchFor = scratch(cacheRoot);
        const dumps = NxWorkspace.cache({ workspaceRoot, name: 'rasm-nx-swift-manifests', schema: Schema.String });
        const dump = (file: string) =>
            dumps.read(
                { file },
                hashObject([sourceHashes.get(file) ?? '', stamp]),
                Clock.monotonicTimeNanos.pipe(
                    Effect.map((now) => deadline - now),
                    Effect.filterOrFail(
                        (left) => left > 0n,
                        () => expired(file),
                    ),
                    Effect.flatMap((left) => run(['swift', 'package', '--package-path', dirname(file), '--scratch-path', scratchFor(dirname(file)), '--experimental-skip-acquiring-lock', 'dump-package'], { cwd: workspaceRoot, within: Duration.nanos(left) })),
                    Effect.catchTag('TimeoutError', () => expired(file)),
                    Effect.map(Struct.get('stdout')),
                ),
            );
        return {
            developer,
            installed,
            dump,
            read: Effect.fnUntraced(function* (file: string) {
                const tools = released(TOOLS_RELEASE)(yield* (yield* FileSystem.FileSystem).readFileString(resolve(workspaceRoot, file)));
                const required = [...Option.toArray(tools).map((held) => ({ ...held, subject: 'swift-tools-version' })), BUILD_CACHING];
                yield* compiler.pipe(
                    Option.flatMap((running) => Array.findFirst(required, ({ rank }) => rank > running.rank).pipe(Option.map((held) => [held, running] as const))),
                    Option.match({ onNone: () => Effect.void, onSome: ([held, running]) => Effect.fail(new NewerToolsError({ message: `${file}: ${held.subject} needs Swift ${held.text}, and ${TOOLCHAIN_ENVIRONMENT.join(', ')} select Swift ${running.text}` })) }),
                );
                const dumped = yield* decodeDumped(yield* dump(file));
                const folder = dirname(file);
                const singleRegular = dumped.targets.filter(({ type }) => type === 'regular' || type === 'executable').length === 1;
                const resolvedTargets = yield* Effect.forEach(dumped.targets, (target) => Effect.map(resolveTargetPath(workspaceRoot, folder, target, singleRegular), (path) => ({ ...target, path })));
                const targetDirs = resolvedTargets.map(({ path }) => NxWorkspace.normalizeRoot(posix.join(folder, path)));
                const globOf = (dir: string) => (dir === '.' ? '**/*' : posix.join(escapeGlob(dir), '**/*'));
                const listings = Array.dedupe(targetDirs).map(globOf);
                const fileGroups = listings.length > 0 ? yield* Effect.tryPromise({ try: () => multiGlobWithWorkspaceContext(workspaceRoot, targetDirs.map(globOf)), catch: (cause) => new Cause.UnknownError(cause, 'Failed to list Swift package sources') }) : [];
                const targetNames = new Set(resolvedTargets.map(Struct.get('name')));
                const explicitExecutables = new Set(dumped.products.filter(({ type }) => 'executable' in type).flatMap(Struct.get('targets')));
                const products = [...dumped.products, ...resolvedTargets.filter(({ type, name }) => type === 'executable' && !explicitExecutables.has(name)).map(({ name }) => ({ name, targets: [name], type: { executable: null } }))].map(({ name, targets, type }: (typeof dumped.products)[number]) => ({
                    name,
                    targets,
                    type,
                    binary:
                        'executable' in type
                            ? name
                            : UndefinedOr.map(
                                  type.library?.find((linkage) => linkage === 'dynamic'),
                                  () => `lib${name}.dylib`,
                              ),
                }));
                const targets = resolvedTargets.map((target, index) => {
                    const targetDir = targetDirs[index] ?? posix.join(folder, target.path);
                    const excluded = target.exclude.map((entry) => posix.join(targetDir, entry));
                    const listed = fileGroups[index] ?? [];
                    const found = listed
                        .filter((entry) => !excluded.some((skip) => entry === skip || entry.startsWith(`${skip}/`)))
                        .map((entry) => relative(targetDir, entry))
                        .toSorted();
                    const isClang = !found.some((e) => extname(e) === '.swift') && found.some((e) => C_FAMILY_EXTENSIONS.has(extname(e)));
                    const moduleType = Record.get(FIXED_MODULE_TYPES, target.type).pipe(Option.getOrElse(() => (isClang ? ('ClangTarget' as const) : ('SwiftTarget' as const))));
                    const targetDependencies = Array.dedupe(target.dependencies.flatMap(({ byName, target: dep }) => Array.fromNullishOr(byName?.[0] ?? dep?.[0]).filter((name) => targetNames.has(name))));
                    const productDependencies: readonly { readonly used: string; readonly owner: string | null }[] = target.dependencies.flatMap(({ product, byName }) => [
                        ...Array.fromNullishOr(product).map(([used, owner]) => ({ used, owner })),
                        ...Array.fromNullishOr(byName?.[0])
                            .filter((name) => !targetNames.has(name))
                            .map((used) => ({ used, owner: null })),
                    ]);
                    return {
                        name: target.name,
                        type: target.type,
                        moduleType,
                        path: target.path,
                        sources: found,
                        shaders: listed.some((entry) => extname(entry) === '.metal'),
                        exclude: target.exclude,
                        pkgConfig: target.pkgConfig?.match(/\S+/gv) ?? [],
                        publicHeadersPath: target.publicHeadersPath ?? undefined,
                        settings: Record.values(Record.union(Array.groupBy(dumped.defaultSettings, Struct.get('tool')), Array.groupBy(target.settings, Struct.get('tool')), (base, own) => own.flatMap((row) => (row.kind.defaults === undefined ? [row] : base))))
                            .flat()
                            .filter((row) => row.kind.defaults === undefined),
                        pluginUsages: target.pluginUsages ?? [],
                        targetDependencies,
                        productDependencies,
                        resources: target.resources.map(({ path }) => posix.join(targetDir, path)),
                    };
                });
                return {
                    decoded: {
                        name: dumped.name,
                        platforms: dumped.platforms.map(({ platformName, version }) => ({ name: platformName, version })),
                        cLanguageStandard: dumped.cLanguageStandard ?? undefined,
                        cxxLanguageStandard: dumped.cxxLanguageStandard ?? undefined,
                        products,
                        targets,
                        remoteDependencies: dumped.dependencies.flatMap(({ sourceControl = [] }) => sourceControl.flatMap(({ location: { remote = [] }, requirement }) => remote.map(({ urlString }) => ({ url: urlString, ranges: requirement?.range ?? [] })))),
                        localDependencies: dumped.dependencies.flatMap(({ fileSystem = [] }) => fileSystem.map(({ identity, path, nameForTargetDependencyResolutionOnly }) => ({ key: (nameForTargetDependencyResolutionOnly ?? identity).toLowerCase(), path }))),
                    },
                    listings,
                };
            }),
        };
    }),
} as const;

type SwiftPackage = Effect.Success<ReturnType<Effect.Success<ReturnType<typeof SwiftPackage.open>>['read']>>['decoded'];

// --- [EXPORTS] -------------------------------------------------------------------------

export { SwiftPackage };
