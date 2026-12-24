import { join, posix, resolve } from 'node:path';
import { platform } from 'node:process';
import { escapeGlob } from '@nx/devkit';
import { hashFile, hashObject, isCI } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Clock, Config, Duration, Effect, FileSystem, Option, Record, Schema, Struct, UndefinedOr } from 'effect';
import { hashMultiGlobWithWorkspaceContext, multiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import which from 'which';
import { runSanitized } from '#/run-sanitized';

// --- [VALUES] --------------------------------------------------------------------------

const DEFAULT_SOURCE_DIRS = ['Sources', 'Source', 'src', 'srcs'] as const;
const SPECIAL_DIRS: Record.ReadonlyRecord<string, string> = { test: 'Tests', plugin: 'Plugins' };
const FIXED_MODULE_TYPES: Record.ReadonlyRecord<string, 'SystemLibraryTarget' | 'PluginTarget' | 'BinaryTarget'> = { system: 'SystemLibraryTarget', plugin: 'PluginTarget', binary: 'BinaryTarget' };
const C_FAMILY_EXTENSIONS = new Set(['.c', '.m', '.mm', '.C', '.cc', '.cp', '.cpp', '.cxx', '.c++', '.cppm', '.ixx']);
const COMPILER_RELEASE = /Swift version (?<major>\d+)\.(?<minor>\d+)/v;
const TOOLS_RELEASE = /^\u{FEFF}?\/\/\s*swift-tools-version:\s*(?<major>\d+)\.(?<minor>\d+)/v;
const LITERAL_PATH = /"(?<path>[^\n"\/\\]+(?:\/[^\n"\/\\]+)+)"/gv;
const BUILD_CACHING = { flag: '--enable-build-caching', text: '6.5', rank: 6005 } as const;
const TOOLCHAIN_ENVIRONMENT = ['DEVELOPER_DIR', 'TOOLCHAINS', 'EXTERNAL_TOOLCHAINS_DIR'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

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
const Selected = Schema.Struct(Struct.Record(['swift', 'compilerVersion'], Schema.NonEmptyString));
const decodeTargetInfo = Schema.decodeEffect(Schema.Struct({ compilerVersion: Schema.NonEmptyString }).pipe(Schema.fromJsonString));

class NewerToolsError extends Schema.TaggedError<NewerToolsError, { readonly brand: unique symbol }>()('NewerToolsError', { message: Schema.String }) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TOOLCHAIN]

const released = (pattern: RegExp) => (text: string) => Option.fromNullishOr(pattern.exec(text)?.groups).pipe(Option.map(({ major, minor }) => ({ text: `${major}.${minor}`, rank: Number(major) * 1000 + Number(minor) })));

const toolchain = Effect.fnUntraced(function* (workspaceRoot: string) {
    const selection = yield* Config.all(Record.map(Struct.Record(TOOLCHAIN_ENVIRONMENT, Config.NonEmptyString), (read, name) => Config.option(read(name))));
    const selectedEnv = Record.map(selection, Option.getOrNull);
    return yield* platform === 'darwin'
        ? Effect.gen(function* () {
              const fs = yield* FileSystem.FileSystem;
              const swift = yield* Effect.tryPromise({ try: () => which('swift', { nothrow: true }), catch: (cause) => new Cause.UnknownError(cause, 'Failed to locate swift') }).pipe(Effect.flatMap(Effect.fromNullishOr), Effect.option);
              const developer = yield* Effect.fromOption(swift).pipe(
                  Effect.andThen(Effect.firstSuccessOf([Effect.fromOption(selection.DEVELOPER_DIR), fs.readLink('/var/db/xcode_select_link'), Effect.map(runSanitized(['xcode-select', '--print-path']), ({ stdout }) => stdout.trim())])),
                  Effect.tap(fs.access),
                  Effect.option,
              );
              const located = Option.match(Option.all([developer, swift]), { onNone: Array.empty<string>, onSome: ([dev, bin]) => [join(dev, '..', 'version.plist'), bin] });
              const locatedHashes = located.map((at) => [at, hashFile(at)] as const);
              const selected = yield* Effect.fromOption(Option.liftPredicate(located, Array.isReadonlyArrayNonEmpty)).pipe(
                  Effect.flatMap(() =>
                      NxWorkspace.cache({ workspaceRoot, name: 'rasm-nx-swift-toolchain', schema: Selected }).read(
                          selectedEnv,
                          hashObject(locatedHashes),
                          Effect.all(
                              {
                                  swift: Effect.map(runSanitized(['xcrun', '--sdk', 'macosx', '--find', 'swift']), ({ stdout }) => stdout.trim()).pipe(Effect.tap(fs.access)),
                                  compilerVersion: runSanitized(['xcrun', '--sdk', 'macosx', 'swift-frontend', '-print-target-info']).pipe(
                                      Effect.flatMap(({ stdout }) => decodeTargetInfo(stdout)),
                                      Effect.map(Struct.get('compilerVersion')),
                                  ),
                              },
                              { concurrency: 'unbounded' },
                          ),
                      ),
                  ),
                  Effect.option,
              );
              const extraSwift = selected.pipe(
                  Option.map(Struct.get('swift')),
                  Option.filter((at) => !located.includes(at)),
              );
              const installed = [...located, ...Option.toArray(extraSwift)];
              const installedHashes = [...locatedHashes, ...Option.toArray(extraSwift).map((at) => [at, hashFile(at)] as const)];
              const compiler = Option.map(selected, Struct.get('compilerVersion'));
              return { developer, installed, compiler: Option.flatMap(compiler, released(COMPILER_RELEASE)), stamp: hashObject([...installedHashes, ['compilerVersion', Option.getOrNull(compiler)], ...Record.toEntries(selectedEnv)]) };
          })
        : Effect.succeed({ developer: Option.none<string>(), installed: Array.empty<string>(), compiler: Option.none<{ readonly text: string; readonly rank: number }>(), stamp: hashObject([['compilerVersion', null], ...Record.toEntries(selectedEnv)]) });
});

const scratch = (cacheRoot: string) => (folder: string) => join(cacheRoot, 'swiftpm', folder, '.build');

// --- [PACKAGES]

const manifestSources = (file: string) => [escapeGlob(file), posix.join(escapeGlob(posix.dirname(file)), 'Package@swift-*.swift')];

const resolveTargetPath = Effect.fnUntraced(function* (workspaceRoot: string, folder: string, target: { readonly name: string; readonly type: string; readonly path?: string | null }, singleRegular: boolean) {
    const fs = yield* FileSystem.FileSystem;
    const special = SPECIAL_DIRS[target.type];
    const candidates: Array.NonEmptyReadonlyArray<string> = special === undefined ? [`Sources/${target.name}`, ...DEFAULT_SOURCE_DIRS.slice(1).map((dir) => `${dir}/${target.name}`), ...(singleRegular ? DEFAULT_SOURCE_DIRS : [])] : [`${special}/${target.name}`, special];
    return target.path ?? (yield* Effect.findFirst(candidates, (candidate) => fs.exists(resolve(workspaceRoot, folder, candidate))).pipe(Effect.map(Option.getOrElse(() => candidates[0]))));
});

const SwiftPackage = {
    environment: TOOLCHAIN_ENVIRONMENT,
    caching: BUILD_CACHING.flag,
    home: { variable: 'HOME', links: ['Library/Caches/org.swift.swiftpm'], copies: ['Library/org.swift.swiftpm/configuration/*.json'] },
    cacheRoot: Config.NonEmptyString('CACHE_DIR'),
    scratch,
    manifestSources,
    products: (scratchDir: string, configuration: 'Debug' | 'Release') => join(scratchDir, 'out', 'Products', configuration),
    traited: (scratchDir: string, traits: readonly string[]) => Array.match(traits, { onEmpty: () => ({ scratch: scratchDir, flags: Array.empty<string>() }), onNonEmpty: (enabled) => ({ scratch: `${scratchDir}-${enabled.join('-')}`, flags: ['--traits', enabled.join(',')] }) }),
    open: Effect.fnUntraced(function* ({ workspaceRoot, manifests, cacheRoot }: { readonly workspaceRoot: string; readonly manifests: readonly string[]; readonly cacheRoot: string }) {
        const limit = yield* Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_SWIFT_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600), Config.map(Duration.seconds));
        const deadline = (yield* Clock.monotonicTimeNanos) + Duration.toNanosUnsafe(limit);
        const expired = (file: string) => NxError.of({ _tag: 'Refused', detail: `timed out after ${Duration.format(limit)}, NX_SWIFT_PROJECT_GRAPH_TIMEOUT sets the limit in seconds` }, file);
        const [{ developer, installed, compiler, stamp }, sources] = yield* Effect.all(
            [
                toolchain(workspaceRoot),
                manifests.length === 0 || platform !== 'darwin' ? Effect.succeed(Array.empty<string>()) : Effect.tryPromise({ try: () => hashMultiGlobWithWorkspaceContext(workspaceRoot, manifests.map(manifestSources)), catch: (cause) => new Cause.UnknownError(cause, 'Failed to hash Swift package manifests') }),
            ],
            { concurrency: 'unbounded' },
        ).pipe(Effect.timeoutOrElse({ duration: limit, orElse: () => expired(workspaceRoot) }));
        const sourceHashes = new Map(Array.zip(manifests, sources));
        const scratchFor = scratch(cacheRoot);
        const dumps = NxWorkspace.cache({ workspaceRoot, name: 'rasm-nx-swift-manifests', schema: Schema.String });
        const dump = (file: string) => {
            const folder = posix.dirname(file);
            return dumps.read(
                { file },
                hashObject([sourceHashes.get(file) ?? '', stamp]),
                Clock.monotonicTimeNanos.pipe(
                    Effect.map((now) => deadline - now),
                    Effect.filterOrFail(
                        (left) => left > 0n,
                        () => expired(file),
                    ),
                    Effect.flatMap((left) => runSanitized(['swift', 'package', '--package-path', folder, '--scratch-path', scratchFor(folder), '--experimental-skip-acquiring-lock', 'dump-package'], { cwd: workspaceRoot, within: Duration.nanos(left) })),
                    Effect.catchTag('TimeoutError', () => expired(file)),
                    Effect.map(Struct.get('stdout')),
                ),
            );
        };
        return {
            developer,
            installed,
            dump,
            read: Effect.fnUntraced(function* (file: string) {
                const fs = yield* FileSystem.FileSystem;
                const tools = released(TOOLS_RELEASE)(yield* fs.readFileString(resolve(workspaceRoot, file)));
                const required = [...Option.toArray(tools).map((held) => ({ ...held, subject: 'swift-tools-version' })), { ...BUILD_CACHING, subject: `swift build ${BUILD_CACHING.flag}` }];
                yield* compiler.pipe(
                    Option.flatMap((running) => Array.findFirst(required, ({ rank }) => rank > running.rank).pipe(Option.map((held) => [held, running] as const))),
                    Option.match({ onNone: () => Effect.void, onSome: ([held, running]) => Effect.fail(new NewerToolsError({ message: `${file}: ${held.subject} needs Swift ${held.text}, and ${TOOLCHAIN_ENVIRONMENT.join(', ')} select Swift ${running.text}` })) }),
                );
                const dumped = yield* decodeDumped(yield* dump(file));
                const folder = posix.dirname(file);
                const singleRegular = dumped.targets.filter(({ type }) => type === 'regular' || type === 'executable').length === 1;
                const resolvedTargets = yield* Effect.forEach(dumped.targets, (target) => Effect.map(resolveTargetPath(workspaceRoot, folder, target, singleRegular), (path) => ({ ...target, path })), { concurrency: 'unbounded' });
                const targetDirs = resolvedTargets.map(({ path }) => NxWorkspace.normalizeRoot(posix.join(folder, path)));
                const uniqueDirs = Array.dedupe(targetDirs);
                const listings = uniqueDirs.map((dir) => (dir === '.' ? '**/*' : posix.join(escapeGlob(dir), '**/*')));
                const fileGroups = listings.length > 0 ? yield* Effect.tryPromise({ try: () => multiGlobWithWorkspaceContext(workspaceRoot, listings), catch: (cause) => new Cause.UnknownError(cause, 'Failed to list Swift package sources') }) : [];
                const filesByDir = new Map(Array.zip(uniqueDirs, fileGroups));
                const reads = yield* Effect.forEach(
                    resolvedTargets,
                    ({ type }, index) =>
                        type === 'plugin'
                            ? Effect.forEach(
                                  (filesByDir.get(targetDirs[index] ?? '') ?? []).filter((entry) => posix.extname(entry) === '.swift'),
                                  (entry) => fs.readFileString(resolve(workspaceRoot, entry)),
                                  { concurrency: 'unbounded' },
                              ).pipe(
                                  Effect.map((texts) =>
                                      Array.dedupe(
                                          texts
                                              .flatMap((text) => text.matchAll(LITERAL_PATH).toArray())
                                              .flatMap(({ groups }) => Array.fromNullishOr(groups?.['path']))
                                              .map((path) => posix.join(folder, path))
                                              .filter(NxWorkspace.isWorkspacePath),
                                      ),
                                  ),
                                  Effect.flatMap(
                                      Effect.filter(
                                          (path) =>
                                              fs.stat(resolve(workspaceRoot, path)).pipe(
                                                  Effect.map((found) => found.type === 'File'),
                                                  Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(false)),
                                              ),
                                          { concurrency: 'unbounded' },
                                      ),
                                  ),
                              )
                            : Effect.succeed(Array.empty<string>()),
                    { concurrency: 'unbounded' },
                );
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
                    const excluded = target.exclude.map((entry) => NxWorkspace.normalizeRoot(posix.join(targetDir, entry)));
                    const listed = filesByDir.get(targetDir) ?? [];
                    const found = listed
                        .filter((entry) => !excluded.some((skip) => entry === skip || entry.startsWith(`${skip}/`)))
                        .map((entry) => posix.relative(targetDir, entry))
                        .toSorted();
                    const isClang = !found.some((e) => posix.extname(e) === '.swift') && found.some((e) => C_FAMILY_EXTENSIONS.has(posix.extname(e)));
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
                        reads: reads[index] ?? [],
                        shaders: listed.some((entry) => posix.extname(entry) === '.metal'),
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

export { NewerToolsError, SwiftPackage };
