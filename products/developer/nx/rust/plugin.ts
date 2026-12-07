import { basename, dirname, join, posix, resolve } from 'node:path';
import process from 'node:process';
import { DependencyType, escapeGlob, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { getNamedInputs, mergeTargetConfigurations, quoteShellArg } from '@nx/devkit/internal';
import { createPlugin } from '@rasm/nx/plugin';
import { run } from '@rasm/process/run';
import { Array, Cause, Config, Effect, Equal, FileSystem, Graph, Match, Option, Predicate, Record, Result, Schema, SchemaGetter, String, Struct, UndefinedOr } from 'effect';
import { Toml } from 'effect/encoding';
import type { cargo } from '#/executors/cargo/executor';

// --- [TYPES] ---------------------------------------------------------------------------

type CargoCommandOption = cargo['commands'][number];

interface CrateMember {
    readonly name: string;
    readonly version: string;
    readonly manifest_path: string;
    readonly readme: string | null;
    readonly publish: readonly string[] | null;
    readonly dependencies: readonly { readonly path?: string }[];
    readonly targets: readonly { readonly kind: readonly string[]; readonly crate_types: readonly string[]; readonly name: string; readonly src_path: string; readonly test: boolean; readonly doctest: boolean }[];
    readonly metadata: { readonly nx?: { readonly implicitDependencies?: readonly string[]; readonly platforms?: readonly string[]; readonly tags?: readonly string[]; readonly targets?: Record.ReadonlyRecord<string, TargetConfiguration> } } | null;
    readonly root: string;
    readonly versioned: boolean;
    readonly registry: string | undefined;
    readonly built: readonly string[];
    readonly products: readonly { readonly folder: readonly string[]; readonly file: string }[];
    readonly packages: Record.ReadonlyRecord<string, string>;
    readonly packable: boolean;
    readonly linted: readonly string[];
    readonly strategies: readonly string[];
}

interface CargoWorkspace {
    readonly root: string;
    readonly memberGlobs: readonly string[];
    readonly clippyDirs: readonly string[];
    readonly members: readonly CrateMember[];
    readonly libraries: readonly string[];
    readonly sheared: boolean;
    readonly collected: boolean;
    readonly configs: readonly string[];
    readonly lock: string;
    readonly inputs: readonly string[];
    readonly unification: string;
    readonly compiler: readonly string[];
    readonly nextest: readonly string[];
    readonly profiles: readonly string[];
    readonly deny: readonly string[];
    readonly artifacts: readonly string[];
}

interface Prepared {
    readonly byRoot: ReadonlyMap<string, Result.Result<CargoWorkspace, Error>>;
    readonly ownerByManifest: ReadonlyMap<string, string>;
    readonly memberRoots: ReadonlySet<string>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'Cargo.toml';
const COMPILER_FLAGS = ['--locked', '--keep-going', '--message-format', 'json-diagnostic-rendered-ansi'] as const;
const SOURCES = ['default', '^default'];
const CARGO_PACKAGE_NAME = /^[\p{XID_Start}_][\p{XID_Continue}-]*$/u;
const NX_PROJECT_PATTERN = /^!|[*|{}()[:]/u;
const LAYOUT_PATTERNS = ['src/{main,lib}.rs', '{src/bin,examples,tests,benches}/{*.rs,*/main.rs}', 'build.rs', '{README,README.md,README.txt}'] as const;
const ENVIRONMENT_VARS = {
    target: 'CARGO_BUILD_TARGET',
    unification: 'CARGO_RESOLVER_FEATURE_UNIFICATION',
    unified: 'CARGO_UNSTABLE_FEATURE_UNIFICATION',
    lock: 'CARGO_RESOLVER_LOCKFILE_PATH',
    clippy: 'CLIPPY_CONF_DIR',
    targetDirectory: 'CARGO_TARGET_DIR',
    buildDirectory: 'CARGO_BUILD_TARGET_DIR',
    toolchain: 'RUSTUP_TOOLCHAIN',
} as const;
const CONFIG_ENV_VARS = Record.values(ENVIRONMENT_VARS);
const RUSTC_ENV_VARS = ['RUSTC', 'RUSTC_WRAPPER', 'RUSTC_WORKSPACE_WRAPPER', 'RUSTDOC', 'RUSTFLAGS', 'RUSTDOCFLAGS'] as const;
const HOST_ARCH: Record.ReadonlyRecord<string, string> = { arm64: 'aarch64', x64: 'x86_64', ia32: 'i686', riscv64: 'riscv64gc', ppc64: 'powerpc64le', s390x: 's390x' };
const CONFIGS = {
    settings: ['.cargo/config.toml', '.cargo/config'],
    toolchain: ['rust-toolchain.toml', 'rust-toolchain'],
    clippy: ['.clippy.toml', 'clippy.toml'],
    nextest: ['.config/nextest.toml'],
    ...Record.map({ deny: 'deny', exceptions: 'deny.exceptions' }, (stem) => [`${stem}.toml`, `.${stem}.toml`, `.cargo/${stem}.toml`, `.config/${stem}.toml`]),
};

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct(
        Struct.Record(
            ['buildTargetName', 'checkTargetName', 'fixTargetName', 'testTargetName', 'packTargetName', 'installTargetName', 'cleanTargetName', 'attachTargetName', 'checkRustTargetName', 'fixRustTargetName', 'upgradeTargetName', 'upgradeCargoTargetName', 'moduleFilesEnvPrefix'],
            Schema.optionalKey(Schema.NonEmptyString),
        ),
    ),
) {}

const OptionalStrings = Schema.Array(Schema.String).pipe(Schema.optionalKey);

const Metadata = <S extends Schema.Decoder<string>>(WorkspacePath: S) =>
    Schema.fromJsonString(
        Schema.Struct({
            packages: Schema.Array(
                Schema.Struct({
                    name: Schema.String,
                    version: Schema.String,
                    manifest_path: WorkspacePath,
                    readme: Schema.NullOr(Schema.String),
                    publish: Schema.String.pipe(Schema.Array, Schema.NullOr),
                    dependencies: Schema.Array(Schema.Struct({ path: Schema.optionalKey(WorkspacePath) })),
                    targets: Schema.Array(Schema.Struct({ kind: Schema.Array(Schema.String), crate_types: Schema.Array(Schema.String), name: Schema.String, src_path: WorkspacePath, test: Schema.Boolean, doctest: Schema.Boolean })),
                    metadata: Schema.NullOr(
                        Schema.Struct({
                            'cargo-shear': Schema.optionalKey(Schema.Unknown),
                            nx: Schema.optionalKey(
                                Schema.Struct({
                                    implicitDependencies: OptionalStrings,
                                    platforms: OptionalStrings,
                                    tags: OptionalStrings,
                                    targets: Schema.optionalKey(
                                        Schema.Record(
                                            Schema.String,
                                            Schema.declare((row: unknown): row is TargetConfiguration => Predicate.isObject(row)),
                                        ),
                                    ),
                                }),
                            ),
                        }),
                    ),
                }),
            ),
            workspace_root: WorkspacePath,
            target_directory: WorkspacePath,
            metadata: Schema.NullOr(
                Schema.Struct({
                    'cargo-shear': Schema.optionalKey(Schema.Unknown),
                    dylint: Schema.optionalKey(Schema.Struct({ libraries: Schema.Array(Schema.Struct({ path: Schema.optionalKey(Schema.String) })) })),
                }),
            ),
        }),
    );

const RootManifest = Schema.Struct({
    workspace: Schema.optionalKey(Schema.Struct({ members: OptionalStrings })),
    profile: Schema.optionalKey(Schema.Record(Schema.String, Schema.Struct({ inherits: Schema.optionalKey(Schema.String), panic: Schema.optionalKey(Schema.String) }))),
});

const ClippyEnvSetting = Schema.Union([Schema.String, Schema.Struct({ value: Schema.optionalKey(Schema.String), force: Schema.optionalKey(Schema.Boolean), relative: Schema.optionalKey(Schema.Boolean) })]);

const Settings = Schema.fromJsonString(
    Schema.Struct({
        env: Schema.optionalKey(Schema.Struct({ CLIPPY_CONF_DIR: Schema.optionalKey(ClippyEnvSetting) })),
        unstable: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)),
        build: Schema.optionalKey(Schema.Struct({ target: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.String)])) })),
        resolver: Schema.optionalKey(Schema.Struct({ 'feature-unification': Schema.optionalKey(Schema.String), 'lockfile-path': Schema.optionalKey(Schema.String) })),
    }),
);

const Environment = Config.all(Record.map(ENVIRONMENT_VARS, (name) => Config.option(Config.NonEmptyString(name))));

// --- [OPERATIONS] ----------------------------------------------------------------------

const workspacePath = (at: string) => posix.join('{workspaceRoot}', escapeGlob(at));

const isForeignProject = (entry: string) => !CARGO_PACKAGE_NAME.test(entry) && !NX_PROJECT_PATTERN.test(entry);

const workspaceGlob = (dir: string, pattern: string) => (dir === '.' ? posix.join('{workspaceRoot}', pattern) : posix.join('{workspaceRoot}', escapeGlob(dir), pattern));

const hostTriples = (): readonly string[] => {
    const rustArch = HOST_ARCH[process.arch] ?? process.arch;
    const known: Record.ReadonlyRecord<string, readonly string[]> = { darwin: [`${rustArch}-apple-darwin`], win32: [`${rustArch}-pc-windows-msvc`], linux: [`${rustArch}-unknown-linux-gnu`, `${rustArch}-unknown-linux-musl`] };
    return known[process.platform] ?? [`${rustArch}-unknown-${process.platform}`];
};

const upliftedFile = (name: string, crateType: string, target: string | undefined): Option.Option<string> => {
    const isWindows = target === undefined ? process.platform === 'win32' : target.includes('-windows-');
    const isDarwin = target === undefined ? process.platform === 'darwin' : target.includes('-apple-darwin') || target.includes('-apple-ios');
    const isWasm = target !== undefined && (target.startsWith('wasm32-') || target.startsWith('wasm64-'));
    const isMsvc = target === undefined ? process.platform === 'win32' : target.endsWith('-msvc');
    const os = Array.findFirst(
        [
            [isWindows, 'windows'],
            [isDarwin, 'darwin'],
            [isWasm, 'wasm'],
        ] as const,
        ([flag]) => flag,
    ).pipe(
        Option.map(([, kind]) => kind),
        Option.getOrElse(() => 'unix' as const),
    );
    const stem = name.replaceAll('-', '_');
    return Match.value(crateType).pipe(
        Match.when('bin', () => Option.some({ windows: `${name}.exe`, wasm: `${name}.wasm`, darwin: name, unix: name }[os])),
        Match.whenOr('cdylib', 'dylib', () => Option.some({ windows: `${stem}.dll`, darwin: `lib${stem}.dylib`, wasm: `${stem}.wasm`, unix: `lib${stem}.so` }[os])),
        Match.when('staticlib', () => Option.some(isMsvc ? `${stem}.lib` : `lib${stem}.a`)),
        Match.orElse(Option.none<string>),
    );
};

const uplifts = ({ kind, crate_types }: { readonly kind: readonly string[]; readonly crate_types: readonly string[] }) => Equal.equals(kind, crate_types);

const collectProducts = (own: readonly { readonly name: string; readonly crate_types: readonly string[] }[], triples: readonly { readonly folder: readonly string[]; readonly target: string | undefined }[]) =>
    Array.cartesian(own, triples).flatMap(([{ name, crate_types }, { folder, target }]) => Array.getSomes(crate_types.map((crateType) => Option.map(upliftedFile(name, crateType, target), (file) => ({ folder, file })))));

const resolveOriginDir = (cwd: string, key: string, fallback: string) =>
    run(['cargo', '-Zunstable-options', 'config', 'get', '--format', 'toml', '--show-origin', key], { cwd, env: { RUSTC_BOOTSTRAP: '1' } }).pipe(
        Effect.map(({ stdout }) => {
            const line = String.split(stdout, '\n').find((entry) => entry.includes('# '));
            const origin = line === undefined ? undefined : line.slice(line.indexOf('# ') + 2).trim();
            return origin === undefined || origin.length === 0 ? fallback : dirname(dirname(origin));
        }),
        Effect.orElseSucceed(() => fallback),
    );

const readWorkspace = Effect.fnUntraced(function* ({ workspaceRoot, ancestors, isContained, relativize }: createPlugin<Options>, manifestFile: string, files: ReadonlySet<string>) {
    const fs = yield* FileSystem.FileSystem;
    const Local = Schema.String.pipe(Schema.decode({ decode: SchemaGetter.transform(relativize), encode: SchemaGetter.forbiddenEncoding }));
    const { packages, metadata, target_directory, workspace_root: root } = yield* run(['cargo', 'metadata', '--format-version', '1', '--no-deps'], { cwd: join(workspaceRoot, posix.dirname(manifestFile)) }).pipe(Effect.map(Struct.get('stdout')), Effect.flatMap(Schema.decodeEffect(Metadata(Local))));
    const cwd = join(workspaceRoot, root);
    const nearest = (names: readonly string[], folder = root) => Array.cartesianWith(ancestors(posix.join(folder, MANIFEST)), names, posix.join).filter((file) => files.has(file));
    const decodeRootManifest = fs.readFileString(join(workspaceRoot, posix.join(root, MANIFEST))).pipe(
        Effect.map(Toml.parse),
        Effect.flatMap(Effect.fromResult),
        Effect.flatMap(Schema.decodeUnknownEffect(RootManifest)),
        Effect.mapError((cause) => new Cause.UnknownError(cause, `${posix.join(root, MANIFEST)} does not decode`)),
    );
    const readSettings = run(['cargo', '-Zunstable-options', 'config', 'get', '--format', 'json'], { cwd, env: { RUSTC_BOOTSTRAP: '1' } }).pipe(Effect.map(Struct.get('stdout')), Effect.flatMap(Schema.decodeEffect(Settings)));
    const [{ workspace: rootWorkspace, profile = {} }, settings, environment] = yield* Effect.all([decodeRootManifest, readSettings, Environment], { concurrency: 'unbounded' });
    const nearestSettings = nearest(CONFIGS.settings);
    const primarySettingsDir = nearestSettings[0] === undefined ? cwd : join(workspaceRoot, posix.dirname(posix.dirname(nearestSettings[0])));
    const configuredLock = settings.resolver?.['lockfile-path'];
    const lockBase = configuredLock !== undefined && nearestSettings.length > 1 ? yield* resolveOriginDir(cwd, 'resolver.lockfile-path', primarySettingsDir) : primarySettingsDir;
    const lock = Option.firstSomeOf([Option.map(environment.lock, (value) => resolve(cwd, value)), Option.map(Option.fromUndefinedOr(configuredLock), (value) => resolve(lockBase, value))]).pipe(
        Option.getOrElse(() => join(cwd, 'Cargo.lock')),
        relativize,
    );
    const triples = Option.firstSomeOf([Option.map(environment.target, Array.ensure), Option.map(Option.fromUndefinedOr(settings.build?.target), Array.ensure)]).pipe(
        Option.match({
            onNone: (): readonly { readonly folder: readonly string[]; readonly target: string | undefined }[] => [{ folder: [], target: undefined }],
            onSome: (targets): readonly { readonly folder: readonly string[]; readonly target: string | undefined }[] => targets.map((target) => ({ folder: [basename(target, '.json')], target })),
        }),
    );
    const clippyRow = UndefinedOr.map(settings.env?.CLIPPY_CONF_DIR, (row) => (Predicate.isString(row) ? { value: row, force: false, relative: false } : { value: row.value, force: row.force === true, relative: row.relative === true }));
    const resolvedClippyBase = nearestSettings.length === 1 ? Effect.succeed(primarySettingsDir) : resolveOriginDir(cwd, 'env.CLIPPY_CONF_DIR', primarySettingsDir);
    const clippyBase = clippyRow?.relative === true ? yield* resolvedClippyBase : cwd;
    const layeredClippy = Option.map(Option.fromUndefinedOr(clippyRow?.value), (at) => resolve(clippyBase, at));
    const inheritedClippy = Option.map(environment.clippy, (at) => resolve(cwd, at));
    const clippyDirs = Array.getSomes(clippyRow?.force === true ? [layeredClippy, inheritedClippy] : [inheritedClippy, layeredClippy]).map(relativize);
    const crates = packages.map((crate) => ({
        ...crate,
        root: posix.dirname(crate.manifest_path),
        versioned: crate.version !== '0.0.0' || crate.publish === null,
        registry: crate.publish !== null && Predicate.isTupleOf(crate.publish, 1) && crate.publish[0] !== 'crates-io' ? crate.publish[0] : undefined,
    }));
    const roots = crates.map(Struct.get('root'));
    const edges = crates.flatMap(({ dependencies }, source) => dependencies.flatMap(({ path = [] }) => path).map((path) => ({ source, target: roots.indexOf(path), data: undefined }))).filter(({ target }) => target >= 0);
    const graph = Graph.fromSnapshot({ type: 'directed', nodes: crates.map((data, index) => ({ index, data })), edges: edges.map((edge, index) => ({ ...edge, index })) });
    const binaryIndices = crates.flatMap(({ targets }, index) => (targets.some(({ kind }) => kind.includes('bin')) ? [index] : []));
    const binaryClosure = new Set(binaryIndices.length === 0 ? [] : graph.pipe(Graph.dfs({ start: binaryIndices }), Graph.values, Array.fromIterable).map(Struct.get('root')));
    const profiles = Record.keys(Record.filter(profile, ({ inherits }) => inherits !== undefined));
    const strategy = (name: string): string => profile[name]?.panic ?? UndefinedOr.map(profile[name]?.inherits, strategy) ?? 'unwind';
    const strategies = Array.dedupeWith(['release', ...profiles], (left, right) => strategy(left) === strategy(right)).filter((name) => strategy(name) !== strategy('dev'));
    const unstable = Record.keys(settings.unstable ?? {});
    const featureUnificationEnabled = Option.getOrElse(environment.unified, () => settings.unstable?.['feature-unification']);
    const unification = featureUnificationEnabled === true || featureUnificationEnabled === 'true' ? Option.getOrElse(environment.unification, () => settings.resolver?.['feature-unification'] ?? 'selected') : 'selected';
    const configs = nearest([...CONFIGS.settings, ...CONFIGS.toolchain]);
    const variables = [
        [['BUILD'], ['TARGET', ...RUSTC_ENV_VARS]],
        [['ENCODED'], ['RUSTFLAGS', 'RUSTDOCFLAGS']],
        [Array.dedupe([...hostTriples(), ...triples.flatMap(Struct.get('folder'))]).map((triple) => `TARGET_${triple}`), ['LINKER', 'RUNNER', 'RUSTFLAGS', 'RUSTDOCFLAGS']],
        [['dev', 'release', 'test', 'bench', ...profiles].map((name) => `PROFILE_${name}`), ['INHERITS', 'OPT_LEVEL', 'DEBUG', 'SPLIT_DEBUGINFO', 'STRIP', 'DEBUG_ASSERTIONS', 'OVERFLOW_CHECKS', 'LTO', 'PANIC', 'CODEGEN_UNITS', 'RPATH', 'TRIM_PATHS', 'CODEGEN_BACKEND', 'RUSTFLAGS']],
        [['UNSTABLE'], unstable],
        [['RESOLVER'], ['FEATURE_UNIFICATION', 'LOCKFILE_PATH']],
    ] as const;
    const memberGlobs = (rootWorkspace?.members ?? []).map((pattern) => (root === '.' ? posix.join(pattern, MANIFEST) : posix.join(escapeGlob(root), pattern, MANIFEST)));
    return {
        root,
        memberGlobs,
        clippyDirs,
        members: crates.map((crate, index) => {
            const own = crate.targets.filter(uplifts);
            const reached = graph.pipe(Graph.dfs({ start: [index] }), Graph.values, Array.fromIterable).filter((other) => other !== crate);
            return {
                ...crate,
                built: Array.dedupe(own.flatMap(Struct.get('kind'))),
                products: collectProducts(own, triples),
                packages: Record.fromIterableWith(reached, (other) => [other.name, other.root]),
                packable: reached.every(({ publish }) => publish?.length !== 0),
                linted: nearest(CONFIGS.clippy, clippyDirs[0] ?? crate.root).slice(0, 1),
                strategies: binaryClosure.has(crate.root) ? strategies : Array.empty<string>(),
            };
        }),
        libraries: (metadata?.dylint?.libraries ?? [])
            .flatMap(({ path: at = [] }) => at)
            .flatMap((at) => {
                const folder = posix.join(root, at);
                const targets = crates.filter((crate) => crate.root === folder).flatMap(Struct.get('targets'));
                const folders = (library: boolean) => Array.dedupe(targets.filter((target) => (uplifts(target) && !target.kind.includes('bin')) === library).map(({ src_path }) => posix.dirname(src_path)));
                const included = folders(true).length > 0 ? folders(true) : [folder];
                const nested = roots.filter((held) => folder !== '.' && ancestors(held).includes(folder));
                const excluded = Array.difference(Array.dedupe([...folders(false), ...nested]), included);
                return [...included.map((held) => workspaceGlob(held, '**/*')), ...excluded.map((held) => `!${workspaceGlob(held, '**/*')}`)];
            }),
        sheared: [metadata, ...packages.map(Struct.get('metadata'))].some((held) => held?.['cargo-shear'] !== undefined),
        collected: unstable.includes('gc'),
        configs,
        lock,
        inputs: Array.dedupe([lock, posix.join(root, MANIFEST), ...(unification === 'workspace' ? packages.map(Struct.get('manifest_path')) : []), ...configs]),
        unification,
        compiler: Array.dedupe(['RUSTUP_TOOLCHAIN', ...RUSTC_ENV_VARS, ...variables.flatMap(([scopes, keys]) => Array.cartesianWith(scopes, keys, (scope, key) => `CARGO_${scope}_${key}`.toUpperCase().replaceAll(/[-.]/gu, '_')))]),
        nextest: CONFIGS.nextest.map((file) => posix.join(root, file)).filter((file) => files.has(file)),
        profiles,
        deny: Array.take(nearest(CONFIGS.deny), 1).flatMap((file) => [file, ...Array.take(nearest(CONFIGS.exceptions), 1)]),
        artifacts: [target_directory].filter(isContained),
    };
});

const workspaceTargetRows = ({ root: cwd, members, lock, configs, deny, sheared, libraries }: CargoWorkspace, isRootCrate: boolean, { executor, nxExecutor, targetName }: createPlugin<Options>) => {
    const graph = [...Array.dedupe([...members.map(Struct.get('manifest_path')), posix.join(cwd, MANIFEST)]), lock, ...configs].map(workspacePath);
    const denyCommand = ['cargo', 'deny', '--locked', '--workspace', 'check', '--deny', 'warnings', 'bans', 'licenses', 'sources'] as const;
    const advisoriesCommand = ['cargo', 'deny', '--locked', '--workspace', 'check', '--deny', 'warnings', 'advisories'] as const;
    const shearBase = ['cargo', 'shear', '--locked', '--deny-warnings', ...members.flatMap(({ name }) => ['--package', name])] as const;
    const checkCommands = [...(deny.length > 0 ? [[...denyCommand]] : []), ...(sheared ? [[...shearBase]] : [])];
    const checkInputs = [...graph, ...deny.map(workspacePath), ...(deny.length > 0 ? [{ runtime: 'cargo deny --version' }] : []), ...(sheared ? [...members.map(({ root }) => workspaceGlob(root, '**/*.rs')), { runtime: 'cargo shear --version' }] : [])];
    return [
        ...(checkCommands.length > 0
            ? [
                  {
                      name: targetName('check', 'rust'),
                      target: {
                          cache: true,
                          executor: nxExecutor('run'),
                          options: { cwd, commands: checkCommands, parallel: true },
                          inputs: checkInputs,
                          ...(deny.length > 0 && { configurations: { advisories: { commands: [[...advisoriesCommand]] } } }),
                          metadata: { help: { command: deny.length > 0 ? 'cargo deny check --help' : 'cargo shear --help', example: { args: [deny.length > 0 ? '--show-stats' : '--expand'] } } },
                      } satisfies TargetConfiguration,
                  },
              ]
            : []),
        ...(sheared
            ? [
                  {
                      name: isRootCrate ? targetName('fix', 'rust') : targetName('fix'),
                      ...(!isRootCrate && { merge: true }),
                      target: {
                          executor: nxExecutor('run'),
                          options: { cwd, commands: [[...shearBase, '--fix']] },
                          inputs: [...graph, ...members.map(({ root }) => workspaceGlob(root, '**/*.rs')), { runtime: 'cargo shear --version' }],
                          metadata: { help: { command: 'cargo shear --help', example: { args: ['--expand'] } } },
                      } satisfies TargetConfiguration,
                  },
              ]
            : []),
        {
            name: targetName('upgrade', 'cargo'),
            target: {
                executor: executor('upgrade'),
                options: { cwd, ...(libraries.length > 0 && { dylint: true }) },
                inputs: graph,
                metadata: { help: { command: 'cargo upgrade --help', example: { options: { dryRun: true } } } },
            } satisfies TargetConfiguration,
        },
    ];
};

const workspaceClean = ({ root: cwd, collected, libraries }: CargoWorkspace) => ({
    cwd,
    commands: [['cargo', 'clean'] as const],
    ...(collected && { cacheCommands: [['cargo', 'clean', 'gc', '--max-download-age=0 seconds'] as const] }),
    ...(libraries.length > 0 && { cacheFolders: [{ variable: 'DYLINT_DRIVER_PATH', home: '.dylint_drivers' }] }),
    parallelism: false,
    metadata: {
        description: `Removes the build folder of the workspace${collected ? ', and under configuration cache every registry and git download of CARGO_HOME' : ''}`,
        help: { command: 'cargo clean --help', example: { args: ['--dry-run'] } },
    },
});

const buildTestCommands = (hasNextest: boolean, tested: boolean, hasDoctest: boolean): readonly CargoCommandOption[] => {
    const nextest: readonly CargoCommandOption[] = [
        ...(tested
            ? [
                  {
                      args: Array.make('nextest', 'run', '--locked', '--cargo-message-format', 'json-diagnostic-rendered-ansi', '--message-format', 'libtest-json-plus', '--message-format-version', '0.1'),
                      env: { NEXTEST_EXPERIMENTAL_LIBTEST_JSON: '1', NEXTEST_FAILURE_OUTPUT: 'never' },
                      expectTestSuites: true,
                  },
              ]
            : []),
        ...(hasDoctest ? [{ args: Array.make('test', '--doc', '--locked') }] : []),
    ];
    const selected: readonly CargoCommandOption[] = hasNextest ? nextest : [{ args: Array.make('test', '--locked') }];
    return !tested && !hasDoctest ? [] : selected;
};

const buildCrateTargetRows = (workspace: CargoWorkspace, crate: CrateMember, context: createPlugin<Options>, declared: Record.ReadonlyRecord<string, TargetConfiguration>) => {
    const { executor, nxExecutor, targetName, options } = context;
    const { name, root, version, publish, targets, versioned, registry, built, products, packages, packable, linted, strategies } = crate;
    const { root: cwd, profiles, unification } = workspace;
    const cargoTarget = (help: string, targetOptions: cargo, extra: Partial<TargetConfiguration> = {}): TargetConfiguration => ({
        executor: executor('cargo'),
        options: targetOptions,
        inputs: SOURCES,
        metadata: { help: { command: `cargo ${help} --help`, example: { args: ['--verbose'] } } },
        ...extra,
    });
    const selected = {
        cwd,
        packages: { [name]: root },
        ...(unification === 'selected' && { batchGroup: name }),
        ...(options.moduleFilesEnvPrefix !== undefined && { moduleFilesEnvPrefix: options.moduleFilesEnvPrefix }),
    };
    const kinds = new Set(targets.flatMap(Struct.get('kind')));
    const libFlag = built.some((kind) => kind !== 'bin') ? ['--lib'] : [];
    const targetSelection = kinds.has('example') ? [...libFlag, '--bins', '--tests', '--benches'] : ['--all-targets'];
    const features = [...targetSelection, '--all-features'];
    const hasNextest = workspace.nextest.length > 0;
    const tested = targets.some(Struct.get('test'));
    const hasDoctest = targets.some(Struct.get('doctest'));
    const hasDylint = workspace.libraries.length > 0 && process.platform !== 'win32';
    const outputs = (profile: string) => workspace.artifacts.flatMap((artifacts) => products.map(({ folder, file }) => workspacePath(posix.join(artifacts, ...folder, profile, file))));
    const releaseProfile = kinds.has('bin') && profiles.includes('dist') ? 'dist' : 'release';
    const checkedSelections = Array.make([...features, ...COMPILER_FLAGS], ...strategies.map((strategy) => [...features, '--profile', strategy, ...COMPILER_FLAGS]));
    const clippyCommands: Array.NonEmptyReadonlyArray<CargoCommandOption> = Array.map(checkedSelections, (selection) => ({ args: Array.make('clippy', ...selection) }));
    const dylintCommands: readonly CargoCommandOption[] = hasDylint ? Array.map(checkedSelections, (selection) => ({ args: Array.make('dylint', '--all', '--fail-on-no-libraries'), passthroughArgs: [...selection] })) : [];
    const docCommands: readonly CargoCommandOption[] = built.length > 0 ? [{ args: ['doc', '--no-deps', '--all-features', ...COMPILER_FLAGS] }] : [];
    const checkCommands: Array.NonEmptyReadonlyArray<CargoCommandOption> = Array.appendAll(clippyCommands, [...dylintCommands, ...docCommands]);
    const fixCommands: Array.NonEmptyReadonlyArray<CargoCommandOption> = [
        { args: ['clippy', '--fix', '--allow-dirty', ...features, ...COMPILER_FLAGS] },
        ...(hasDylint ? [{ args: Array.make('dylint', '--all', '--fail-on-no-libraries', '--fix'), passthroughArgs: ['--allow-dirty', ...features, ...COMPILER_FLAGS] }] : []),
    ];
    const testCommands = buildTestCommands(hasNextest, tested, hasDoctest);
    const installArgs = Array.make('install', '--path', posix.relative(cwd, root) || '.', ...COMPILER_FLAGS);
    const packed = workspace.artifacts.filter(() => versioned && packable).map((artifacts) => workspacePath(posix.join(artifacts, 'package', `${name}-${version}.crate`)));
    const publishCredential = registry === undefined ? 'CARGO_REGISTRY_TOKEN' : `CARGO_REGISTRIES_${String.kebabToSnake(registry).toUpperCase()}_TOKEN`;
    const registryFlags = registry === undefined ? [] : ['--registry', quoteShellArg(registry)];
    const publishCommand = ['cargo', 'publish', '--package', quoteShellArg(name), ...registryFlags, '--locked'].join(' ');
    const previewCommand = ['cargo', 'publish', ...Record.keys({ ...packages, [name]: root }).flatMap((pkg) => ['--package', quoteShellArg(pkg)]), ...registryFlags, '--dry-run', '--locked'].join(' ');
    const buildProfiles = Record.fromIterableWith(profiles, (profile) => [profile, { commands: [{ args: ['build', ...COMPILER_FLAGS, '--profile', profile] }], outputs: outputs(profile) }]);
    const lintInputs = [...SOURCES, ...linted.map(workspacePath), { env: 'CLIPPY_CONF_DIR' }, ...(hasDylint ? [...workspace.libraries, { env: 'DYLINT_RUSTFLAGS' }, { runtime: 'cargo dylint --version' }] : [])];
    const [buildTarget, testTarget, checkTarget, fixTarget, installTarget, packTarget] = [targetName('build'), targetName('test'), targetName('check'), targetName('fix'), targetName('install'), targetName('pack')];
    const row = (targetKey: string, base: TargetConfiguration, release?: boolean) => ({
        name: targetKey,
        ...(release === true && { release: true }),
        target: declared[targetKey] === undefined ? base : mergeTargetConfigurations(declared[targetKey], base),
    });
    const inferredRows = [
        ...(built.length > 0
            ? [
                  row(
                      buildTarget,
                      cargoTarget(
                          'build',
                          { ...selected, commands: [{ args: ['build', ...COMPILER_FLAGS] }], outputs: outputs('debug') },
                          {
                              ...(workspace.artifacts.length > 0 && { cache: true }),
                              configurations: { ...buildProfiles, release: { commands: [{ args: ['build', ...COMPILER_FLAGS, '--profile', releaseProfile] }], outputs: outputs(releaseProfile) } },
                          },
                      ),
                  ),
              ]
            : []),
        ...(Array.isReadonlyArrayNonEmpty(testCommands)
            ? [row(testTarget, cargoTarget(hasNextest && tested ? 'nextest run' : 'test', { ...selected, commands: testCommands }, { cache: true, inputs: [...SOURCES, ...(hasNextest && tested ? [...workspace.nextest.map(workspacePath), { env: 'NEXTEST_PROFILE' }, { runtime: 'cargo nextest --version' }] : [])] }))]
            : []),
        row(checkTarget, cargoTarget('clippy', { ...selected, commands: checkCommands }, { cache: true, inputs: lintInputs, configurations: { clippy: { commands: clippyCommands } } })),
        row(fixTarget, cargoTarget('clippy --fix', { ...selected, commands: fixCommands }, { inputs: lintInputs })),
        ...(kinds.has('bin') && versioned ? [row(installTarget, cargoTarget('install', { cwd, commands: [{ args: installArgs }] }, { configurations: Record.fromIterableWith(profiles, (profile) => [profile, { commands: [{ args: [...installArgs, '--profile', profile] }] }]) }))] : []),
        ...(packed.length > 0 ? [row(packTarget, cargoTarget('package', { cwd, packages: { ...packages, [name]: root }, batchGroup: name, commands: [{ args: ['package', '--no-verify', '--locked'] }] }, { cache: true, outputs: packed }), true)] : []),
        ...(versioned && publish?.length !== 0
            ? [
                  row('nx-release-publish', {
                      executor: nxExecutor('release-publish'),
                      options: { cwd, commands: [publishCommand], preview: [previewCommand], credentials: [publishCredential] },
                      inputs: SOURCES,
                      metadata: { help: { command: 'cargo publish --help', example: { options: { dryRun: true } } } },
                  }),
              ]
            : []),
        ...(root === cwd
            ? workspaceTargetRows(workspace, true, context).map((entry) => {
                  const existing = declared[entry.name];
                  return { ...entry, target: existing === undefined ? entry.target : mergeTargetConfigurations(existing, entry.target) };
              })
            : []),
    ];
    const inferredNames = new Set(inferredRows.map(Struct.get('name')));
    return [...inferredRows, ...Record.collect(declared, (key, target) => (inferredNames.has(key) ? [] : [{ name: key, target }])).flat()];
};

const crateProject = (workspace: CargoWorkspace, crate: CrateMember, roots: ReadonlySet<string>, stated: TargetConfiguration['inputs'], context: createPlugin<Options>) => {
    const { name, root, targets, versioned, registry } = crate;
    const { implicitDependencies = [], platforms, tags, targets: declared = {} } = crate.metadata?.nx ?? {};
    const { root: cwd, profiles, lock } = workspace;
    const folders = Array.dedupe(targets.map(({ src_path }) => posix.dirname(src_path)));
    const read = [...folders.map((at) => workspaceGlob(at, '**/*')), ...Array.fromNullishOr(crate.readme).map((at) => workspacePath(posix.join(root, at)))];
    return {
        name: String.kebabToSnake(name),
        ...(platforms !== undefined && platforms.length > 0 && { metadata: { platforms } }),
        namedInputs: {
            default: [...(stated ?? (folders.includes(root) ? ['{projectRoot}/**/*'] : [posix.join('{projectRoot}', MANIFEST), ...read])), ...workspace.inputs.map(workspacePath), { runtime: 'rustc -vV' }, ...workspace.compiler.map((env) => ({ env }))],
        },
        implicitDependencies: [...implicitDependencies.filter(Predicate.not(isForeignProject)), ...Array.dedupe(crate.dependencies.flatMap(({ path = [] }) => path).filter((at) => roots.has(at))).map((at) => `directory:${escapeGlob(at)}`)],
        ...(versioned && { release: { version: { versionActionsOptions: { workspace: posix.join(cwd, MANIFEST), lock, ...(registry !== undefined && { registry }) } } } }),
        ...(tags !== undefined && tags.length > 0 && { tags: [...tags] }),
        clean:
            root === cwd
                ? workspaceClean(workspace)
                : {
                      cwd,
                      commands: ['dev', 'release', ...profiles].map((profile) => Array.make('cargo', 'clean', '--package', name, '--profile', profile, '--locked')),
                      parallelism: false,
                      metadata: { help: { command: 'cargo clean --help', example: { args: ['--dry-run'] } } },
                  },
        targets: buildCrateTargetRows(workspace, crate, context, declared),
    };
};

const workspaceSources = (cargo: CargoWorkspace, { ancestors, isContained }: createPlugin<Options>) => {
    const configGlobs = ancestors(posix.join(cargo.root, MANIFEST)).flatMap((dir) => [...CONFIGS.settings, ...CONFIGS.toolchain, ...CONFIGS.deny, ...CONFIGS.exceptions].map((file) => escapeGlob(posix.join(dir, file))));
    const nextestGlobs = CONFIGS.nextest.map((file) => escapeGlob(posix.join(cargo.root, file)));
    const clippyRoots = Array.dedupe([...cargo.clippyDirs.filter(isContained), ...cargo.members.map(Struct.get('root'))]);
    const clippyGlobs = clippyRoots.flatMap((dir) => ancestors(posix.join(dir, MANIFEST)).flatMap((parent) => CONFIGS.clippy.map((file) => escapeGlob(posix.join(parent, file)))));
    const layoutGlobs = cargo.members.flatMap(({ root }) => LAYOUT_PATTERNS.map((pattern) => (root === '.' ? pattern : posix.join(escapeGlob(root), pattern))));
    return Array.dedupe([
        escapeGlob(posix.join(cargo.root, MANIFEST)),
        escapeGlob(posix.join(cargo.root, 'project.json')),
        escapeGlob(posix.join(cargo.root, 'package.json')),
        ...cargo.memberGlobs,
        ...cargo.members.map(({ manifest_path }) => escapeGlob(manifest_path)),
        ...configGlobs,
        ...nextestGlobs,
        ...clippyGlobs,
        ...layoutGlobs,
    ]);
};

const readProjects = (cargo: CargoWorkspace, context: createPlugin<Options>, memberRoots: ReadonlySet<string>) => {
    const crates = Record.fromIterableWith(cargo.members, (crate) => [crate.root, crateProject(cargo, crate, memberRoots, getNamedInputs(join(context.workspaceRoot, crate.root), context)['default'], context)]);
    return { ...(context.isProject(cargo.root) && !(cargo.root in crates) ? { [cargo.root]: { clean: workspaceClean(cargo), targets: workspaceTargetRows(cargo, false, context) } } : {}), ...crates };
};

const foreignEdges = ({ members }: CargoWorkspace): readonly RawProjectGraphDependency[] => members.flatMap(({ root, metadata }) => (metadata?.nx?.implicitDependencies ?? []).filter(isForeignProject).map((target) => ({ source: root, target, type: DependencyType.implicit })));

const prepareWorkspaces = Effect.fnUntraced(function* (missed: Array.NonEmptyReadonlyArray<string>, _options: Options, context: createPlugin<Options>) {
    const configured = Record.values(CONFIGS).flatMap((names) => names.map((file) => `**/${file}`));
    const foundGroups = yield* Effect.tryPromise({ try: () => context.multiGlob(configured), catch: (cause) => new Cause.UnknownError(cause, 'Failed to glob Cargo configuration files') });
    const files = new Set([...context.configFiles, ...foundGroups.flat()]);
    const sorted = missed.toSorted((left, right) => left.split('/').length - right.split('/').length || left.localeCompare(right));
    const byRoot = new Map<string, Result.Result<CargoWorkspace, Error>>();
    const ownerByManifest = new Map<string, string>();
    const covered = new Set<string>();
    const recordReading = (file: string, reading: Result.Result<CargoWorkspace, Error>) =>
        Effect.sync(() =>
            Result.match(reading, {
                onFailure: () => byRoot.set(file, reading),
                onSuccess: (workspace) => {
                    const rootManifest = posix.join(workspace.root, MANIFEST);
                    byRoot.set(rootManifest, reading);
                    covered.add(rootManifest);
                    workspace.members.forEach(({ manifest_path }) => {
                        covered.add(manifest_path);
                        ownerByManifest.set(manifest_path, rootManifest);
                    });
                },
            }),
        );
    yield* Effect.forEach(
        sorted,
        (file) =>
            covered.has(file)
                ? Effect.void
                : readWorkspace(context, file, files).pipe(
                      Effect.result,
                      Effect.tap((reading) => recordReading(file, reading)),
                  ),
        { discard: true },
    );
    const memberRoots = new Set([
        ...context.configFiles.map(posix.dirname),
        ...Array.fromIterable(byRoot.values())
            .filter(Result.isSuccess)
            .flatMap(({ success }) => success.members.map(Struct.get('root'))),
    ]);
    return { byRoot, ownerByManifest, memberRoots } satisfies Prepared;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: `**/${MANIFEST}`,
    options: Options,
    technology: 'rust',
    versionActions: true,
    dependencies: true,
    prepare: prepareWorkspaces,
    nodes: (file, _options, context, prepared) =>
        Option.match(Option.fromUndefinedOr(prepared.byRoot.get(file)), {
            onSome: Result.match({
                onFailure: Effect.fail,
                onSuccess: (workspace) => ({
                    projects: readProjects(workspace, context, prepared.memberRoots),
                    edges: foreignEdges(workspace),
                    sources: workspaceSources(workspace, context),
                    environment: CONFIG_ENV_VARS,
                }),
            }),
            onNone: () =>
                Option.match(Option.fromUndefinedOr(prepared.ownerByManifest.get(file)), {
                    onNone: () => undefined,
                    onSome: (owner) => ({ sources: [escapeGlob(file), escapeGlob(owner)], environment: CONFIG_ENV_VARS }),
                }),
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
