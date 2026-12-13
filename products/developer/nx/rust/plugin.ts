import { basename, dirname, join, posix, resolve } from 'node:path';
import process from 'node:process';
import { DependencyType, escapeGlob, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { getNamedInputs, mergeTargetConfigurations, quoteShellArg } from '@nx/devkit/internal';
import { Plugin, type TargetRow } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Config, Effect, Equal, FileSystem, Function, Graph, Option, Order, Predicate, Record, Result, Schema, SchemaGetter, Stream, String, Struct, UndefinedOr, flow } from 'effect';
import type { runCargo } from '#/executors/cargo/executor';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'Cargo.toml';
const COMPILER_FLAGS = ['--locked', '--keep-going', '--message-format', 'json-diagnostic-rendered-ansi'] as const;
const SOURCES = ['default', '^default'];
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
    warnings: 'CARGO_BUILD_WARNINGS',
} as const;
const CONFIG_ENV_VARS = Record.values(ENVIRONMENT_VARS);
const RUSTC_ENV_VARS = ['RUSTC', 'RUSTC_WRAPPER', 'RUSTC_WORKSPACE_WRAPPER', 'RUSTDOC', 'RUSTFLAGS', 'RUSTDOCFLAGS'] as const;
const CONFIGS = {
    settings: ['.cargo/config.toml', '.cargo/config'],
    toolchain: ['rust-toolchain.toml', 'rust-toolchain'],
    clippy: ['.clippy.toml', 'clippy.toml'],
    nextest: ['.config/nextest.toml'],
    mutants: ['.cargo/mutants.toml'],
    insta: ['.config/insta.yaml', 'insta.yaml', '.insta.yaml'],
};
const ROOTED = [...CONFIGS.nextest, ...CONFIGS.mutants, ...CONFIGS.insta];
const INSTA_ENV_VARS = ['INSTA_UPDATE', 'INSTA_FORCE_UPDATE', 'INSTA_FORCE_PASS', 'INSTA_REQUIRE_FULL_MATCH', 'INSTA_GLOB_FILTER', 'INSTA_WORKSPACE_ROOT'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const OptionalStrings = Schema.Array(Schema.String).pipe(Schema.optionalKey);
const BenchProfile = Schema.Literals(['timing', 'alloc', 'counters', 'instructions', 'paired']);
const Warnings = Schema.Literals(['warn', 'allow', 'deny']);

const Metadata = <S extends Schema.Decoder<string>>(WorkspacePath: S) =>
    Schema.Struct({
        packages: Schema.Array(
            Schema.Struct({
                name: Schema.String,
                version: Schema.String,
                manifest_path: WorkspacePath,
                readme: Schema.NullOr(Schema.String),
                publish: Schema.String.pipe(Schema.Array, Schema.NullOr),
                dependencies: Schema.Array(Schema.Struct({ name: Schema.String, path: Schema.optionalKey(WorkspacePath) })),
                targets: Schema.Array(Schema.Struct({ kind: Schema.Array(Schema.String), crate_types: Schema.Array(Schema.String), name: Schema.String, src_path: WorkspacePath, test: Schema.Boolean, doctest: Schema.Boolean })),
                metadata: Schema.NullOr(
                    Schema.Struct({
                        'cargo-shear': Schema.optionalKey(Schema.Unknown),
                        nx: Schema.optionalKey(
                            Schema.Struct({
                                ...Struct.Record(['implicitDependencies', 'platforms', 'tags'], OptionalStrings),
                                host: Schema.optionalKey(Schema.NonEmptyString),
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
        cwd: WorkspacePath,
        target_directory: WorkspacePath,
        metadata: Schema.NullOr(
            Schema.Struct({
                'cargo-shear': Schema.optionalKey(Schema.Unknown),
                dylint: Schema.optionalKey(Schema.Struct({ libraries: Schema.Array(Schema.Struct({ path: Schema.optionalKey(Schema.String) })) })),
            }),
        ),
    }).pipe(Schema.encodeKeys({ cwd: 'workspace_root' }), Schema.fromJsonString);

const RootManifest = Schema.Struct({
    workspace: Schema.optionalKey(Schema.Struct({ members: OptionalStrings })),
    profile: Schema.optionalKey(Schema.Record(Schema.String, Schema.Struct({ inherits: Schema.optionalKey(Schema.String), panic: Schema.optionalKey(Schema.String) }))),
});

const Settings = Schema.Struct({
    env: Schema.optionalKey(Schema.Struct({ CLIPPY_CONF_DIR: Schema.optionalKey(Schema.Union([Schema.String, Schema.Struct({ value: Schema.optionalKey(Schema.String), force: Schema.optionalKey(Schema.Boolean), relative: Schema.optionalKey(Schema.Boolean) })])) })),
    unstable: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)),
    build: Schema.optionalKey(Schema.Struct({ target: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.String)])), warnings: Schema.optionalKey(Warnings) })),
    resolver: Schema.optionalKey(Schema.Struct({ 'feature-unification': Schema.optionalKey(Schema.String), 'lockfile-path': Schema.optionalKey(Schema.String) })),
});

const Mutants = Schema.Struct({ output: Schema.optionalKey(Schema.String) });

const Environment = Config.all(Record.map(ENVIRONMENT_VARS, (name) => Config.option(Config.NonEmptyString(name))));

// --- [OPERATIONS] ----------------------------------------------------------------------

const isForeignProject = (entry: string) => !/^[\p{XID_Start}_][\p{XID_Continue}-]*$/u.test(entry) && !/^!|[*|{}()[:]/u.test(entry);

const uplifts = ({ kind, crate_types }: { readonly kind: readonly string[]; readonly crate_types: readonly string[] }) => Equal.equals(kind, crate_types);

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${MANIFEST}`,
    options: Schema.Struct(Struct.Record(['benchOutputPath', 'baselinesPath', 'ledgerPath'], Schema.optionalKey(Schema.NonEmptyString))),
    technology: 'rust',
    versionActions: true,
    dependencies: true,
    nodes: (missed, context) =>
        Stream.paginate(
            Array.sortWith(missed, (file) => file.split('/').length, Order.Number),
            Effect.fnUntraced(
                function* ([first]: Array.NonEmptyReadonlyArray<string>) {
                    const { workspaceRoot, configFiles, options, executor, nxExecutor, targetName, isProject, relativize, glob } = context;
                    const [fs, { run }, { Toml }] = yield* Effect.all([FileSystem.FileSystem, Effect.promise(() => import('@rasm/process/child/run')), Effect.promise(() => import('effect/encoding'))]);
                    const { packages, metadata, target_directory, cwd } = yield* run(['cargo', 'metadata', '--format-version', '1', '--no-deps'], { cwd: join(workspaceRoot, posix.dirname(first)) }).pipe(
                        Effect.map(Struct.get('stdout')),
                        Effect.flatMap(Schema.decodeEffect(Metadata(Schema.String.pipe(Schema.decode({ decode: SchemaGetter.transform(relativize), encode: SchemaGetter.forbiddenEncoding }))))),
                    );
                    const directory = join(workspaceRoot, cwd);
                    const manifest = posix.join(cwd, MANIFEST);
                    const [{ workspace, profile = {} }, configured, environment] = yield* Effect.all(
                        [
                            fs.readFileString(join(directory, MANIFEST)).pipe(
                                Effect.flatMap(flow(Toml.parse, Effect.fromResult)),
                                Effect.flatMap(Schema.decodeUnknownEffect(RootManifest)),
                                Effect.mapError((cause) => new Cause.UnknownError(cause, `${manifest} does not decode`)),
                            ),
                            run(['cargo', '-Zunstable-options', 'config', 'get', '--format', 'toml', '--show-origin'], { cwd: directory, env: { RUSTC_BOOTSTRAP: '1' } }).pipe(Effect.map(Struct.get('stdout'))),
                            Environment,
                        ],
                        { concurrency: 'unbounded' },
                    );
                    const settings = yield* Effect.fromResult(Toml.parse(configured)).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Settings)));
                    const origin = (fragment: string) =>
                        Option.fromUndefinedOr(String.split(configured, '\n').find((line) => line.includes(fragment) && line.includes(' # '))).pipe(
                            Option.map((line) => dirname(dirname(line.slice(line.lastIndexOf(' # ') + 3)))),
                            Option.getOrElse(() => directory),
                        );
                    const lock = Option.firstSomeOf([Option.map(environment.lock, (at) => resolve(directory, at)), Option.map(Option.fromUndefinedOr(settings.resolver?.['lockfile-path']), (at) => resolve(origin('resolver.lockfile-path = '), at))]).pipe(
                        Option.getOrElse(() => join(directory, 'Cargo.lock')),
                        relativize,
                    );
                    const triples = Option.firstSomeOf([Option.map(environment.target, Array.ensure), Option.map(Option.fromUndefinedOr(settings.build?.target), Array.ensure)]).pipe(
                        Option.filter(Array.isArrayNonEmpty),
                        Option.match({
                            onNone: () => Array.of({ folder: Array.empty<string>(), target: Array.empty<string>() }),
                            onSome: Array.map((target) => ({ folder: [basename(target, '.json')], target: ['--target', target.endsWith('.json') ? resolve(origin(`"${target}"`), target) : target] })),
                        }),
                    );
                    const clippy = UndefinedOr.map(settings.env?.CLIPPY_CONF_DIR, (row) => (Predicate.isString(row) ? { value: row, force: false, relative: false } : { value: row.value, force: row.force === true, relative: row.relative === true }));
                    const layered = Option.map(Option.fromUndefinedOr(clippy?.value), (at) => resolve(clippy?.relative === true ? origin('env.CLIPPY_CONF_DIR.value = ') : directory, at));
                    const inherited = Option.map(environment.clippy, (at) => resolve(directory, at));
                    const clippyDirs = Array.getSomes(clippy?.force === true ? [layered, inherited] : [inherited, layered]).map(relativize);
                    const profiles = Record.keys(Record.filter(profile, ({ inherits }) => inherits !== undefined));
                    const strategy = (name: string): string => profile[name]?.panic ?? UndefinedOr.map(profile[name]?.inherits, strategy) ?? 'unwind';
                    const strategies = Array.dedupeWith(['release', ...profiles], (left, right) => strategy(left) === strategy(right)).filter((name) => strategy(name) !== strategy('dev'));
                    const unstable = Record.keys(settings.unstable ?? {});
                    const gate = Option.getOrElse(environment.unified, () => settings.unstable?.['feature-unification']);
                    const unification = gate === true || gate === 'true' ? Option.getOrElse(environment.unification, () => settings.resolver?.['feature-unification'] ?? 'selected') : 'selected';
                    const denied = Option.firstSomeOf([environment.warnings, Option.fromUndefinedOr(settings.build?.warnings)]).pipe(Option.contains('deny'));
                    const linted = (metadata?.dylint?.libraries ?? []).length > 0;
                    const dylint = linted && process.platform !== 'win32';
                    const crates = packages.map((crate) => {
                        const root = posix.dirname(crate.manifest_path);
                        const uplifted = crate.targets.filter(uplifts);
                        const built = Array.dedupe(uplifted.flatMap(Struct.get('kind')));
                        const kinds = new Set(crate.targets.flatMap(Struct.get('kind')));
                        const versioned = crate.version !== '0.0.0' || crate.publish === null;
                        const installable = kinds.has('bin') && versioned;
                        const registry = crate.publish !== null && Predicate.isTupleOf(crate.publish, 1) && crate.publish[0] !== 'crates-io' ? crate.publish[0] : undefined;
                        const folders = Array.dedupe(crate.targets.map(({ src_path }) => posix.dirname(src_path)));
                        const nx = { implicitDependencies: [], platforms: [], tags: [], targets: {}, ...crate.metadata?.nx };
                        const benchmarks = crate.targets
                            .filter(({ kind }) => kind.includes('bench'))
                            .map(({ name }) => ({
                                name,
                                profile: Option.getOrElse(Schema.decodeUnknownOption(BenchProfile)(name), () => 'timing' as const),
                            }));
                        const durable = benchmarks.some(({ profile: mode }) => mode !== 'timing') || crate.dependencies.some(({ name }) => ['criterion', 'tango-bench'].includes(name));
                        const benchProfiles = Array.dedupe(benchmarks.map(Struct.get('profile')));
                        const preferred = BenchProfile.literals.find((mode) => benchProfiles.includes(mode));
                        const tags = Array.dedupe([...nx.tags, ...(durable && benchmarks.length > 0 ? [nx.host === undefined ? 'bench:headless' : 'bench:host'] : [])]);
                        return {
                            ...crate,
                            root,
                            uplifted,
                            built,
                            kinds,
                            versioned,
                            registry,
                            nx: { ...nx, tags },
                            bench: { benchmarks, durable, preferred, benchProfiles },
                            projectMetadata: { ...(nx.platforms.length > 0 && { platforms: nx.platforms }), ...Struct.pick(nx, ['host']) },
                            pathDependencies: crate.dependencies.flatMap(({ path = [] }) => path),
                            features: [...(kinds.has('example') ? [...(built.some((kind) => kind !== 'bin') ? ['--lib'] : []), '--bins', '--tests', '--benches'] : ['--all-targets']), '--all-features'],
                            releaseProfile: installable && profiles.includes('dist') ? 'dist' : 'release',
                            installArgs: Array.make('install', '--path', posix.relative(cwd, root) || '.', ...COMPILER_FLAGS),
                            registryFlags: registry === undefined ? [] : ['--registry', quoteShellArg(registry)],
                            credential: registry === undefined ? 'CARGO_REGISTRY_TOKEN' : `CARGO_REGISTRIES_${String.kebabToSnake(registry).toUpperCase()}_TOKEN`,
                            publishable: versioned && crate.publish?.length !== 0,
                            installable,
                            read: folders.includes(root) ? ['{projectRoot}/**/*'] : [posix.join('{projectRoot}', MANIFEST), ...folders.map((folder) => NxWorkspace.fileset(folder, '**/*')), ...Array.fromNullishOr(crate.readme).map((at) => NxWorkspace.fileset(posix.join(root, at)))],
                            selected: { cwd, packages: { [crate.name]: root }, ...(unification === 'selected' && { batchGroup: crate.name }), ...(dylint && { moduleFilesEnvPrefix: 'RASM_MODULE_FILES_' }), ...(denied && { warnings: 'deny' as const }) },
                        };
                    });
                    const roots = crates.map(Struct.get('root'));
                    const candidates = [
                        ...Array.cartesianWith(NxWorkspace.ancestors(manifest), [...CONFIGS.settings, ...CONFIGS.toolchain], posix.join),
                        ...ROOTED.map((name) => posix.join(cwd, name)),
                        ...Array.dedupe([...clippyDirs.filter(NxWorkspace.isContained), ...roots]).flatMap((folder) => Array.cartesianWith(NxWorkspace.ancestors(posix.join(folder, MANIFEST)), CONFIGS.clippy, posix.join)),
                    ].map(escapeGlob);
                    const found = new Set((yield* glob(candidates)).flat());
                    const nearest = (names: readonly string[], folder: string) => Array.cartesianWith(NxWorkspace.ancestors(posix.join(folder, MANIFEST)), names, posix.join).filter((file) => found.has(file));
                    const graph = Graph.fromSnapshot({
                        type: 'directed',
                        nodes: roots.map((data, index) => ({ index, data })),
                        edges: crates
                            .flatMap(({ pathDependencies }, source) => pathDependencies.map((path) => ({ source, target: roots.indexOf(path), data: undefined })))
                            .filter(({ target }) => target >= 0)
                            .map((edge, index) => ({ ...edge, index })),
                    });
                    const released = new Set(graph.pipe(Graph.dfs({ start: crates.flatMap(({ installable }, index) => (installable ? [index] : [])) }), Graph.values));
                    const configs = nearest([...CONFIGS.settings, ...CONFIGS.toolchain], cwd);
                    const rooted = (names: readonly string[]) => names.map((name) => posix.join(cwd, name)).filter((name) => found.has(name));
                    const nextest = rooted(CONFIGS.nextest);
                    const insta = Array.take(rooted(CONFIGS.insta), 1).map((at) => NxWorkspace.fileset(at));
                    const mutants = yield* Effect.forEach(rooted(CONFIGS.mutants), (at) =>
                        fs.readFileString(join(workspaceRoot, at)).pipe(
                            Effect.flatMap(flow(Toml.parse, Effect.fromResult)),
                            Effect.flatMap(Schema.decodeUnknownEffect(Mutants)),
                            Effect.mapBoth({ onFailure: (cause) => new Cause.UnknownError(cause, `${at} does not decode`), onSuccess: ({ output }) => ({ input: NxWorkspace.fileset(at), output: Option.fromUndefinedOr(output) }) }),
                        ),
                    ).pipe(Effect.map(Array.head));
                    const sheared = [metadata, ...packages.map(Struct.get('metadata'))].some((held) => held?.['cargo-shear'] !== undefined);
                    const artifacts = [target_directory].filter(NxWorkspace.isContained);
                    const libraries = (metadata?.dylint?.libraries ?? [])
                        .flatMap(({ path = [] }) => path)
                        .flatMap((path) => {
                            const folder = posix.join(cwd, path);
                            const [owned, others] = Array.partition(crates.filter((crate) => crate.root === folder).flatMap(Struct.get('targets')), (target) => (uplifts(target) && !target.kind.includes('bin') ? Result.succeed : Result.fail)(posix.dirname(target.src_path)));
                            const included = Array.isReadonlyArrayNonEmpty(owned) ? Array.dedupe(owned) : [folder];
                            const excluded = Array.difference(Array.dedupe([...others, ...roots.filter((held) => folder !== '.' && NxWorkspace.ancestors(held).includes(folder))]), included);
                            return [...included.map((held) => NxWorkspace.fileset(held, '**/*')), ...excluded.map((held) => `!${NxWorkspace.fileset(held, '**/*')}`)];
                        });
                    const types = Array.intersection(
                        ['bin', 'cdylib', 'dylib', 'staticlib'],
                        crates.flatMap(({ uplifted }) => uplifted.flatMap(Struct.get('crate_types'))),
                    );
                    const printed = yield* Effect.forEach(
                        triples,
                        ({ folder, target }) =>
                            run(['rustc', '-Zunstable-options', '--print', 'host-tuple', '--print', 'supported-crate-types', '--print', 'file-names', ...types.flatMap((type) => ['--crate-type', type]), '--crate-name', '___', ...target, '-'], { cwd: directory, env: { RUSTC_BOOTSTRAP: '1' } }).pipe(
                                Effect.map(({ stdout }) => {
                                    const [host = '', ...lines] = String.linesIterator(stdout.trim());
                                    const supported = types.filter((type) => lines.includes(type));
                                    return { host, templates: Array.zipWith(supported, Array.takeRight(lines, supported.length), (type, file) => ({ folder, type, file })) };
                                }),
                            ),
                        { concurrency: 'unbounded' },
                    );
                    const templates = printed.flatMap(Struct.get('templates'));
                    const outputs = (products: readonly { readonly folder: readonly string[]; readonly file: string }[], name: string) => Array.cartesianWith(artifacts, products, (artifact, { folder, file }) => NxWorkspace.fileset(posix.join(artifact, ...folder, name, file)));
                    const cargoTarget = (help: string, cargoOptions: (typeof runCargo)['options']['Encoded'], extra: Partial<TargetConfiguration> = {}): TargetConfiguration => ({
                        executor: executor('cargo'),
                        options: cargoOptions,
                        inputs: SOURCES,
                        metadata: { help: { command: `cargo ${help} --help`, example: { args: ['--verbose'] } } },
                        ...extra,
                    });
                    const graphInputs = [...Array.dedupe([...crates.map(Struct.get('manifest_path')), manifest]), lock, ...configs].map((at) => NxWorkspace.fileset(at));
                    const rustSources = roots.map((root) => NxWorkspace.fileset(root, '**/*.rs'));
                    const shear = ['cargo', 'shear', '--locked', '--deny-warnings', ...crates.flatMap(({ name }) => ['--package', name])] as const;
                    const lintInputs = [{ env: 'CLIPPY_CONF_DIR' }, ...(dylint ? [...libraries, { env: 'DYLINT_RUSTFLAGS' }, { runtime: 'cargo dylint --version' }] : [])];
                    const buildCache = artifacts.length > 0 ? { cache: true } : {};
                    const namedInputs = [
                        ...Array.dedupe([lock, manifest, ...(unification === 'workspace' ? crates.map(Struct.get('manifest_path')) : []), ...configs]).map((at) => NxWorkspace.fileset(at)),
                        { runtime: 'rustc -vV' },
                        ...Array.dedupe([
                            ENVIRONMENT_VARS.toolchain,
                            ...RUSTC_ENV_VARS,
                            ...(
                                [
                                    [['BUILD'], ['TARGET', 'WARNINGS', ...RUSTC_ENV_VARS]],
                                    [['ENCODED'], ['RUSTFLAGS', 'RUSTDOCFLAGS']],
                                    [Array.dedupe([printed[0].host, ...triples.flatMap(Struct.get('folder'))]).map((triple) => `TARGET_${triple}`), ['LINKER', 'RUNNER', 'RUSTFLAGS', 'RUSTDOCFLAGS']],
                                    [['dev', 'release', 'test', 'bench', ...profiles].map((name) => `PROFILE_${name}`), ['INHERITS', 'OPT_LEVEL', 'DEBUG', 'SPLIT_DEBUGINFO', 'STRIP', 'DEBUG_ASSERTIONS', 'OVERFLOW_CHECKS', 'LTO', 'PANIC', 'CODEGEN_UNITS', 'RPATH', 'TRIM_PATHS', 'CODEGEN_BACKEND', 'RUSTFLAGS']],
                                    [['UNSTABLE'], unstable],
                                    [['RESOLVER'], ['FEATURE_UNIFICATION', 'LOCKFILE_PATH']],
                                ] as const
                            ).flatMap(([scopes, keys]) => Array.cartesianWith(scopes, keys, (scope, key) => `CARGO_${scope}_${key}`.toUpperCase().replaceAll(/[-.]/gu, '_'))),
                        ]).map((env) => ({ env })),
                    ];
                    const clean = {
                        cwd,
                        commands: [['cargo', 'clean'] as const],
                        cacheCommands: [{ command: ['cargo', '-Zgc', 'clean', 'gc', '--max-download-age=0 seconds'] as const, env: { RUSTC_BOOTSTRAP: '1' } }],
                        ...(linted && { cacheFolders: [{ variable: 'DYLINT_HOME', directory: 'drivers', home: '.dylint_drivers' }] }),
                        parallelism: false,
                        metadata: {
                            description: 'Removes the build folder of the workspace, and under configuration cache every registry and git download of CARGO_HOME',
                            help: { command: 'cargo clean --help', example: { args: ['--dry-run'] } },
                        },
                    };
                    const shearInputs = [...graphInputs, ...rustSources, { runtime: 'cargo shear --version' }];
                    const shearHelp = { command: 'cargo shear --help', example: { args: ['--expand'] } };
                    const workspaceTargets = (crated: boolean): readonly TargetRow[] => [
                        ...(sheared
                            ? [
                                  { verb: 'check', tool: 'rust', target: { cache: true, executor: nxExecutor('run'), options: { cwd, commands: [[...shear]] }, inputs: shearInputs, metadata: { help: shearHelp } } },
                                  {
                                      verb: 'fix',
                                      ...(crated ? { tool: 'rust' } : { merge: true }),
                                      target: { executor: nxExecutor('run'), options: { cwd, commands: [[...shear, '--fix']] }, inputs: shearInputs, metadata: { help: shearHelp } },
                                  },
                              ]
                            : []),
                        context.upgrade({
                            options: { commands: [{ executor: executor('upgrade'), options: { cwd, ...(linted && { dylint: true }) } }] },
                            inputs: graphInputs,
                            description: 'Upgrades Cargo dependency requirements and the lockfile',
                            help: 'cargo upgrade --help',
                        }),
                    ];
                    return {
                        manifest,
                        manifests: [manifest, ...crates.map(Struct.get('manifest_path'))],
                        result: {
                            projects: {
                                ...(isProject(cwd) && !roots.includes(cwd) && { [cwd]: { clean, targets: workspaceTargets(false) } }),
                                ...Record.fromIterableWith(crates.entries(), ([index, crate]) => {
                                    const { name, root, version, versioned, registry, built, features, installArgs, registryFlags, selected, nx } = crate;
                                    const reached = new Set(graph.pipe(Graph.dfs({ start: [index] }), Graph.values));
                                    const linked = crates.filter((other) => other !== crate && reached.has(other.root));
                                    const bundle = Record.fromIterableWith([...linked, crate], (held) => [held.name, held.root]);
                                    const products = Array.cartesian(crate.uplifted, templates)
                                        .filter(([{ crate_types }, { type }]) => crate_types.includes(type))
                                        .map(([target, { folder, type, file }]) => ({ folder, file: file.replace('___', type === 'bin' ? target.name : target.name.replaceAll('-', '_')) }));
                                    const projectName = String.kebabToSnake(name);
                                    const lint = (selection: readonly string[]) => Array.make({ args: Array.make('clippy', ...selection) }, ...(dylint ? [{ args: Array.make('dylint', '--all', '--fail-on-no-libraries'), passthroughArgs: selection }] : []));
                                    const tested = crate.targets.some(Struct.get('test'));
                                    const doctested = crate.targets.some(Struct.get('doctest'));
                                    const nextested = nextest.length > 0 && tested;
                                    const mutated = crates.filter((other) => crate.pathDependencies.includes(other.root) && other.versioned && !other.targets.some(Struct.get('test'))).map(Struct.get('name'));
                                    const mutation = Option.filter(mutants, () => tested && Array.isReadonlyArrayNonEmpty(mutated)).pipe(Option.map(({ input, output }) => ({ input, folder: Option.map(output, (at) => posix.join(at, projectName)) })));
                                    const snapshots = crate.dependencies.some((dependency) => dependency.name === 'insta') ? [...insta, ...INSTA_ENV_VARS.map((env) => ({ env }))] : [];
                                    const packed = versioned && linked.every((other) => other.publish?.length !== 0) ? artifacts.map((artifact) => NxWorkspace.fileset(posix.join(artifact, 'package', `${name}-${version}.crate`))) : [];
                                    const inputs = [...SOURCES, ...Array.take(nearest(CONFIGS.clippy, clippyDirs[0] ?? root), 1).map((at) => NxWorkspace.fileset(at)), ...lintInputs];
                                    const { benchmarks, durable, preferred, benchProfiles } = crate.bench;
                                    const rows = [
                                        ...Array.match(benchmarks, {
                                            onEmpty: () => [],
                                            onNonEmpty: (targets) => [
                                                {
                                                    name: targetName('bench'),
                                                    target: durable
                                                        ? ({
                                                              executor: executor('bench'),
                                                              options: {
                                                                  cwd,
                                                                  package: name,
                                                                  targets,
                                                                  profile: preferred,
                                                                  outputDir: context.resolveOutput(options.benchOutputPath ?? posix.join(target_directory, 'bench', '{projectName}'), root, projectName),
                                                                  ...NxWorkspace.benchmarkPaths({ root }, context),
                                                              },
                                                              cache: false,
                                                              parallelism: false,
                                                              inputs: SOURCES,
                                                              configurations: {
                                                                  ...Record.fromIterableWith(benchProfiles, (mode) => [mode, { profile: mode }]),
                                                                  ...(preferred !== 'paired' && { update: { updateBaseline: true } }),
                                                                  ...Record.fromIterableWith(
                                                                      benchProfiles.filter((mode) => mode !== 'paired'),
                                                                      (mode) => [`update-${mode}`, { profile: mode, updateBaseline: true }],
                                                                  ),
                                                                  ...(benchProfiles.includes('timing') && { smoke: { profile: 'smoke' } }),
                                                                  ...(benchProfiles.includes('paired') && { 'paired-baseline': { profile: 'paired-baseline' } }),
                                                              },
                                                          } satisfies TargetConfiguration)
                                                        : cargoTarget('bench', { ...selected, commands: [{ args: ['bench', '--locked', '--benches'] }] }, { cache: false, parallelism: false }),
                                                },
                                            ],
                                        }),
                                        ...(built.length > 0
                                            ? [
                                                  {
                                                      name: targetName('build'),
                                                      target: cargoTarget(
                                                          'build',
                                                          { ...selected, commands: [{ args: ['build', ...COMPILER_FLAGS] }], outputs: outputs(products, 'debug') },
                                                          {
                                                              ...buildCache,
                                                              configurations: Record.map({ ...Record.fromIterableBy(profiles, Function.identity), release: crate.releaseProfile }, (held) => ({
                                                                  commands: [{ args: ['build', ...COMPILER_FLAGS, '--profile', held] }],
                                                                  outputs: outputs(products, held),
                                                              })),
                                                          },
                                                      ),
                                                  },
                                              ]
                                            : []),
                                        ...(tested || doctested
                                            ? [
                                                  {
                                                      name: targetName('test'),
                                                      target: cargoTarget(
                                                          nextested ? 'nextest run' : 'test',
                                                          {
                                                              ...selected,
                                                              commands: nextested
                                                                  ? Array.make(
                                                                        {
                                                                            args: Array.make('nextest', 'run', '--locked', '--cargo-message-format', 'json-diagnostic-rendered-ansi', '--message-format', 'libtest-json-plus', '--message-format-version', '0.1'),
                                                                            env: { NEXTEST_EXPERIMENTAL_LIBTEST_JSON: '1', NEXTEST_FAILURE_OUTPUT: 'never' },
                                                                            expectTestSuites: true,
                                                                        },
                                                                        ...(doctested ? [{ args: Array.make('test', '--doc', '--locked') }] : []),
                                                                    )
                                                                  : [{ args: nextest.length > 0 ? Array.make('test', '--doc', '--locked') : Array.make('test', '--locked') }],
                                                          },
                                                          {
                                                              cache: true,
                                                              inputs: [...SOURCES, ...snapshots, ...mutation.pipe(Option.map(Struct.get('input')), Option.toArray), ...(nextested ? [...nextest.map((at) => NxWorkspace.fileset(at)), { env: 'NEXTEST_PROFILE' }, { runtime: 'cargo nextest --version' }] : [])],
                                                              ...Option.match(mutation, {
                                                                  onNone: () => ({}),
                                                                  onSome: ({ folder }) => ({
                                                                      configurations: {
                                                                          mutants: {
                                                                              packages: {},
                                                                              commands: [{ args: Array.make('mutants', ...mutated.flatMap((held) => ['--package', held]), '--test-package', name, ...Option.match(folder, { onNone: Array.empty<string>, onSome: (at) => ['--output', at] })) }],
                                                                              outputs: [relativize(resolve(directory, Option.getOrElse(folder, () => '.'), 'mutants.out'))].filter(NxWorkspace.isContained).map((at) => NxWorkspace.fileset(at)),
                                                                          },
                                                                      },
                                                                  }),
                                                              }),
                                                          },
                                                      ),
                                                  },
                                              ]
                                            : []),
                                        {
                                            name: targetName('check'),
                                            target: cargoTarget(
                                                'clippy',
                                                {
                                                    ...selected,
                                                    commands: [...lint([...features, ...COMPILER_FLAGS]), ...(built.length > 0 ? [{ args: Array.make('doc', '--no-deps', '--all-features', ...COMPILER_FLAGS) }] : [])],
                                                },
                                                {
                                                    cache: true,
                                                    inputs,
                                                    configurations: {
                                                        clippy: { commands: [{ args: ['clippy', ...features, ...COMPILER_FLAGS] }] },
                                                        ...Record.fromIterableWith(released.has(root) ? strategies : [], (panicked) => [panicked, { commands: lint([...features, '--profile', panicked, ...COMPILER_FLAGS]) }]),
                                                    },
                                                },
                                            ),
                                        },
                                        {
                                            name: targetName('fix'),
                                            target: cargoTarget(
                                                'clippy --fix',
                                                {
                                                    ...selected,
                                                    commands: [{ args: ['clippy', '--fix', '--allow-dirty', ...features, ...COMPILER_FLAGS] }, ...(dylint ? [{ args: Array.make('dylint', '--all', '--fail-on-no-libraries', '--fix'), passthroughArgs: ['--allow-dirty', ...features, ...COMPILER_FLAGS] }] : [])],
                                                },
                                                { inputs },
                                            ),
                                        },
                                        ...(crate.installable ? [{ name: targetName('install'), target: cargoTarget('install', { cwd, commands: [{ args: [...installArgs, '--profile', crate.releaseProfile] }] }) }] : []),
                                        ...(packed.length > 0 ? [{ name: targetName('pack'), release: true, target: cargoTarget('package', { cwd, packages: bundle, batchGroup: name, commands: [{ args: ['package', '--no-verify', '--locked'] }] }, { cache: true, outputs: packed }) }] : []),
                                        ...(root === cwd ? workspaceTargets(true) : []),
                                    ];
                                    return [
                                        root,
                                        {
                                            name: projectName,
                                            metadata: crate.projectMetadata,
                                            namedInputs: { default: [...(getNamedInputs(join(workspaceRoot, root), context)['default'] ?? crate.read), ...namedInputs] },
                                            implicitDependencies: [...nx.implicitDependencies.filter(Predicate.not(isForeignProject)), ...Array.dedupe(Array.intersection(crate.pathDependencies, [...configFiles.map(posix.dirname), ...roots])).map(NxWorkspace.projectAt)],
                                            ...(versioned && { release: { version: { versionActionsOptions: { workspace: manifest, lock, ...(registry !== undefined && { registry }) } } } }),
                                            ...(nx.tags.length > 0 && { tags: nx.tags }),
                                            clean:
                                                root === cwd
                                                    ? clean
                                                    : {
                                                          cwd,
                                                          commands: ['dev', 'release', ...profiles].map((held) => Array.make('cargo', 'clean', '--package', name, '--profile', held, '--locked')),
                                                          parallelism: false,
                                                          metadata: { help: { command: 'cargo clean --help', example: { args: ['--dry-run'] } } },
                                                      },
                                            targets: [
                                                ...Record.values(
                                                    Record.union(
                                                        Record.fromIterableWith(rows, (row) => [row.name ?? targetName(row.verb, row.tool), row]),
                                                        Record.map(nx.targets, (target, key) => ({ name: key, target })),
                                                        (row, own) => ({ ...row, target: mergeTargetConfigurations(own.target, row.target) }),
                                                    ),
                                                ),
                                                ...(crate.publishable
                                                    ? [
                                                          context.publish({
                                                              options: {
                                                                  cwd,
                                                                  commands: [['cargo', 'publish', '--package', quoteShellArg(name), ...registryFlags, '--locked'].join(' ')],
                                                                  preview: [['cargo', 'publish', ...Record.keys(bundle).flatMap((held) => ['--package', quoteShellArg(held)]), ...registryFlags, '--dry-run', '--locked'].join(' ')],
                                                                  credentials: [crate.credential],
                                                              },
                                                              help: 'cargo publish --help',
                                                          }),
                                                      ]
                                                    : []),
                                            ],
                                        },
                                    ];
                                }),
                            },
                            edges: crates.flatMap(({ root, nx }) => nx.implicitDependencies.filter(isForeignProject).map((target) => ({ source: root, target, type: DependencyType.implicit }) satisfies RawProjectGraphDependency)),
                            sources: Array.dedupe([
                                ...[manifest, posix.join(cwd, 'project.json'), posix.join(cwd, 'package.json'), ...crates.map(Struct.get('manifest_path'))].map(escapeGlob),
                                ...(workspace?.members ?? []).map((pattern) => posix.join(escapeGlob(cwd), pattern, MANIFEST)),
                                ...candidates,
                                ...Array.cartesianWith(roots, LAYOUT_PATTERNS, (root, pattern) => posix.join(escapeGlob(root), pattern)),
                            ]),
                            environment: CONFIG_ENV_VARS,
                        },
                    };
                },
                (effect, [first, ...rest]) =>
                    effect.pipe(
                        Effect.result,
                        Effect.map((reading) => {
                            const covered = Result.match(reading, { onFailure: () => [first], onSuccess: Struct.get('manifests') });
                            return [covered.map((key) => [key, reading] as const), Option.liftPredicate(Array.difference(rest, covered), Array.isReadonlyArrayNonEmpty<string>)] as const;
                        }),
                    ),
            ),
        ).pipe(
            Stream.runCollect,
            Effect.map(Record.fromEntries),
            Effect.map((readings) => (file: string) => UndefinedOr.map(readings[file], (reading) => Effect.fromResult(reading).pipe(Effect.map(({ manifest, result }) => (manifest === file ? result : { sources: [escapeGlob(file), escapeGlob(manifest)], environment: CONFIG_ENV_VARS }))))),
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
