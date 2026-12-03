import { basename, join, posix, relative, resolve } from 'node:path';
import { arch, platform } from 'node:process';
import { hashArray, normalizePath, type TargetConfiguration } from '@nx/devkit';
import { findProjectForPath, hashObject } from '@nx/devkit/internal';
import { globbed, inside } from '@rasm/nx/files';
import { caching, Root, type Workspace } from '@rasm/nx/inference';
import { spawned } from '@rasm/nx/runtime';
import { Array, Cause, Config, Effect, Equal, FileSystem, Graph, Option, Predicate, Record, Schema, SchemaGetter, String, Struct, UndefinedOr } from 'effect';
import { Toml } from 'effect/encoding';
import { isContainedRelativePath } from 'nx/src/utils/path';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';

// --- [TYPES] ---------------------------------------------------------------------------

type CargoWorkspace = Effect.Success<ReturnType<typeof readWorkspace>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'Cargo.toml';
const CONFIGS = {
    settings: ['.cargo/config.toml', '.cargo/config'],
    toolchain: ['rust-toolchain.toml', 'rust-toolchain'],
    clippy: ['.clippy.toml', 'clippy.toml'],
    nextest: ['.config/nextest.toml'],
    ...Record.map({ deny: 'deny', exceptions: 'deny.exceptions' }, (stem) => [`${stem}.toml`, `.${stem}.toml`, `.cargo/${stem}.toml`, `.config/${stem}.toml`]),
};

// --- [MODELS] --------------------------------------------------------------------------

const WorkspacePath = Schema.String.pipe(Schema.decode({ decode: SchemaGetter.transformEffect((at) => Root.useSync((root) => normalizePath(relative(root, at)) || '.')), encode: SchemaGetter.forbiddenEncoding }));
const Metadata = Schema.fromJsonString(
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
                                implicitDependencies: Schema.String.pipe(Schema.Array, Schema.optionalKey),
                                tags: Schema.String.pipe(Schema.Array, Schema.optionalKey),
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
        metadata: Schema.NullOr(Schema.Struct({ 'cargo-shear': Schema.optionalKey(Schema.Unknown), dylint: Schema.optionalKey(Schema.Struct({ libraries: Schema.Array(Schema.Struct({ path: Schema.optionalKey(Schema.String) })) })) })),
    }),
);
const Dependencies = Schema.optionalKey(Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Struct({ version: Schema.optionalKey(Schema.String), workspace: Schema.optionalKey(Schema.Boolean), path: Schema.optionalKey(Schema.String) })])));
const Platform = Schema.Struct({ dependencies: Dependencies, 'dev-dependencies': Dependencies, 'build-dependencies': Dependencies });
const Manifest = Platform.mapFields(
    Struct.assign({
        package: Schema.optionalKey(Schema.Struct({ version: Schema.optionalKey(Schema.Union([Schema.String, Schema.Struct({ workspace: Schema.Literal(true) })])), name: Schema.String })),
        target: Schema.optionalKey(Schema.Record(Schema.String, Platform)),
        workspace: Schema.optionalKey(Platform.mapFields(Struct.assign({ package: Schema.optionalKey(Schema.Struct({ version: Schema.optionalKey(Schema.String) })) }))),
        profile: Schema.optionalKey(Schema.Record(Schema.String, Schema.Struct({ inherits: Schema.optionalKey(Schema.String), panic: Schema.optionalKey(Schema.String) }))),
    }),
);
const Settings = Schema.Struct({
    env: Schema.optionalKey(Schema.Struct({ CLIPPY_CONF_DIR: Schema.optionalKey(Schema.Union([Schema.String, Schema.Struct({ value: Schema.optionalKey(Schema.String), force: Schema.optionalKey(Schema.Boolean), relative: Schema.optionalKey(Schema.Boolean) })])) })),
    unstable: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)),
    build: Schema.optionalKey(Schema.Struct({ target: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.String)])) })),
    resolver: Schema.optionalKey(Schema.Struct({ 'feature-unification': Schema.optionalKey(Schema.String), 'lockfile-path': Schema.optionalKey(Schema.String) })),
});
const Environment = Config.all(
    Record.map(
        { target: 'CARGO_BUILD_TARGET', unification: 'CARGO_RESOLVER_FEATURE_UNIFICATION', unified: 'CARGO_UNSTABLE_FEATURE_UNIFICATION', lock: 'CARGO_RESOLVER_LOCKFILE_PATH', clippy: 'CLIPPY_CONF_DIR', targetDirectory: 'CARGO_TARGET_DIR', buildDirectory: 'CARGO_BUILD_TARGET_DIR', toolchain: 'RUSTUP_TOOLCHAIN' },
        (name) => Config.option(Config.String(name)),
    ),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readWorkspace = Effect.fnUntraced(function* (workspaceRoot: string, manifest: string, files: ReadonlySet<string>) {
    const fs = yield* FileSystem.FileSystem;
    const { packages, metadata, target_directory, workspace_root: root } = yield* Effect.flatMap(spawned(['cargo', 'metadata', '--format-version', '1', '--no-deps'], { cwd: join(workspaceRoot, posix.dirname(manifest)) }), Schema.decodeEffect(Metadata));
    const cwd = join(workspaceRoot, root);
    const nearest = (names: readonly string[], folder = root) => Array.cartesianWith(ancestorDirectories(posix.join(folder, MANIFEST)), names, posix.join).filter((file) => files.has(file));
    const decoded = <S extends Schema.Decoder<unknown>>(schema: S, file: string) =>
        fs.readFileString(join(workspaceRoot, file)).pipe(
            Effect.map(Toml.parse),
            Effect.flatMap(Effect.fromResult),
            Effect.flatMap(Schema.decodeUnknownEffect(schema)),
            Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode`)),
        );
    const pinned = Effect.forEach(Array.take(nearest(CONFIGS.toolchain), 1), () => Effect.map(spawned(['rustup', 'show', 'active-toolchain'], { cwd }), (stdout) => `+${Array.headNonEmpty(String.split(stdout, ' '))}`)).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
    const [{ profile = {} }, host, toolchain, layers, environment] = yield* Effect.all(
        [
            decoded(Manifest, posix.join(root, MANIFEST)),
            Effect.map(spawned(['rustc', '--print', 'host-tuple'], { cwd }), String.trim),
            pinned,
            Effect.forEach(nearest(CONFIGS.settings), (file) => Effect.map(decoded(Settings, file), (settings) => ({ settings, from: join(workspaceRoot, posix.dirname(posix.dirname(file))) })), { concurrency: 'unbounded' }),
            Environment,
        ],
        { concurrency: 'unbounded' },
    );
    const stated = <A>(exported: Option.Option<A>, field: (settings: typeof Settings.Type) => A | undefined) =>
        Option.firstSomeOf([Option.map(exported, (value) => ({ value, from: cwd })), Array.findFirst(layers, ({ settings, from }) => Option.map(Option.fromUndefinedOr(field(settings)), (value) => ({ value, from })))]);
    const lock = stated(environment.lock, ({ resolver }) => resolver?.['lockfile-path']).pipe(
        Option.map(({ value, from }) => resolve(from, value)),
        Option.getOrElse(() => join(cwd, 'Cargo.lock')),
        (at) => normalizePath(relative(workspaceRoot, at)),
    );
    const triples = Option.match(
        stated<string | readonly string[]>(environment.target, ({ build }) => build?.target),
        { onNone: () => [{ argument: [], folder: [] }], onSome: ({ value, from }) => Array.ensure(value).map((target) => ({ argument: ['--target', target.endsWith('.json') ? resolve(from, target) : target], folder: [basename(target, '.json')] })) },
    );
    const types = Array.difference(Array.dedupe(packages.flatMap(({ targets }) => targets.flatMap(Struct.get('crate_types')))), ['lib', 'rlib']);
    const printed = yield* Effect.forEach(triples, ({ argument }) => spawned(['rustc', ...argument, '--print', 'file-names', '--crate-name', '_', ...types.flatMap((type) => ['--crate-type', type]), '-'], { cwd }), { concurrency: 'unbounded' });
    const uplifted = Array.zip(triples, printed).flatMap(([{ folder }, stdout]) => Array.zip(types, String.split(stdout, '\n')).map(([type, file]) => ({ folder, type, file })));
    const rows = layers.flatMap(({ settings: { env }, from }) => Array.fromNullishOr(env?.CLIPPY_CONF_DIR).map((row) => ({ from, ...(Predicate.isString(row) ? { value: row } : row) })));
    const merged = (option: 'force' | 'relative') => Array.findFirst(rows, (row) => Option.fromUndefinedOr(row[option])).pipe(Option.contains(true));
    const layered = Array.findFirst(rows, ({ value, from }) => Option.map(Option.fromUndefinedOr(value), (at) => resolve(merged('relative') ? from : cwd, at)));
    const inherited = Option.map(environment.clippy, (at) => resolve(cwd, at));
    const clippy = Array.getSomes(merged('force') ? [layered, inherited] : [inherited, layered]).map((at) => normalizePath(relative(workspaceRoot, at)) || '.');
    const uplifts = ({ kind, crate_types }: (typeof packages)[number]['targets'][number]) => Equal.equals(kind, crate_types);
    const crates = packages.map((crate) => ({ ...crate, root: posix.dirname(crate.manifest_path), versioned: crate.version !== '0.0.0' || crate.publish === null, registry: crate.publish !== null && Predicate.isTupleOf(crate.publish, 1) ? { registry: crate.publish[0] } : {} }));
    const roots = crates.map(Struct.get('root'));
    const edges = crates.flatMap(({ dependencies }, source) => dependencies.flatMap(({ path = [] }) => path).map((path) => ({ source, target: roots.indexOf(path), data: undefined }))).filter(({ target }) => target >= 0);
    const graph = Graph.fromSnapshot({ type: 'directed', nodes: crates.map((data, index) => ({ index, data })), edges: edges.map((edge, index) => ({ ...edge, index })) });
    const profiles = Record.keys(Record.filter(profile, ({ inherits }) => inherits !== undefined));
    const strategy = (name: string): string => profile[name]?.panic ?? UndefinedOr.map(profile[name]?.inherits, strategy) ?? 'unwind';
    const strategies = Array.dedupeWith(['release', ...profiles], (left, right) => strategy(left) === strategy(right)).filter((name) => strategy(name) !== strategy('dev'));
    const unstable = Array.dedupe(layers.flatMap(({ settings }) => Record.keys(settings.unstable ?? {})));
    const unified = Option.exists(
        stated<unknown>(environment.unified, (settings) => settings.unstable?.['feature-unification']),
        ({ value }) => value === true || value === 'true',
    );
    const unification = Option.match(unified ? stated(environment.unification, ({ resolver }) => resolver?.['feature-unification']) : Option.none(), { onNone: () => 'selected', onSome: Struct.get('value') });
    const configs = nearest([...CONFIGS.settings, ...CONFIGS.toolchain]);
    const rustc = ['RUSTC', 'RUSTC_WRAPPER', 'RUSTC_WORKSPACE_WRAPPER', 'RUSTDOC', 'RUSTFLAGS', 'RUSTDOCFLAGS'] as const;
    const variables = [
        [['BUILD'], ['TARGET', ...rustc]],
        [['ENCODED'], ['RUSTFLAGS', 'RUSTDOCFLAGS']],
        [Array.dedupe([host, ...triples.flatMap(Struct.get('folder'))]).map((triple) => `TARGET_${triple}`), ['LINKER', 'RUNNER', 'RUSTFLAGS', 'RUSTDOCFLAGS']],
        [['dev', 'release', 'test', 'bench', ...profiles].map((name) => `PROFILE_${name}`), ['INHERITS', 'OPT_LEVEL', 'DEBUG', 'SPLIT_DEBUGINFO', 'STRIP', 'DEBUG_ASSERTIONS', 'OVERFLOW_CHECKS', 'LTO', 'PANIC', 'CODEGEN_UNITS', 'RPATH', 'TRIM_PATHS', 'CODEGEN_BACKEND', 'RUSTFLAGS']],
        [['UNSTABLE'], unstable],
        [['RESOLVER'], ['FEATURE_UNIFICATION', 'LOCKFILE_PATH']],
    ] as const;
    return {
        root,
        members: crates.map((crate, index) => {
            const own = crate.targets.filter(uplifts);
            const reached = graph.pipe(Graph.dfs({ start: [index] }), Graph.values, Array.fromIterable).filter((other) => other !== crate);
            return {
                ...crate,
                built: Array.dedupe(own.flatMap(Struct.get('kind'))),
                products: Array.cartesian(own, uplifted).flatMap(([{ name, crate_types }, { folder, type, file }]) => (crate_types.includes(type) ? [{ folder, file: file.replace('_', name) }] : [])),
                packages: Record.fromIterableWith(reached, (other) => [other.name, other.root]),
                packable: reached.every(({ publish }) => publish?.length !== 0),
                linted: nearest(CONFIGS.clippy, clippy[0] ?? crate.root).slice(0, 1),
                strategies,
            };
        }),
        libraries: (metadata?.dylint?.libraries ?? [])
            .flatMap(({ path: at = [] }) => at)
            .flatMap((at) => {
                const folder = posix.join(root, at);
                const targets = crates.filter((crate) => crate.root === folder).flatMap(Struct.get('targets'));
                const folders = (library: boolean) => Array.dedupe(targets.filter((target) => (uplifts(target) && !target.kind.includes('bin')) === library).map(({ src_path }) => posix.dirname(src_path)));
                const included = folders(true).length > 0 ? folders(true) : [folder];
                const nested = roots.filter((held) => folder !== '.' && held !== folder && inside(folder)(held));
                const excluded = Array.difference(Array.dedupe([...folders(false), ...nested]), included);
                return [...included.map((held) => posix.join('{workspaceRoot}', held, '**/*')), ...excluded.map((held) => posix.join('!{workspaceRoot}', held, '**/*'))];
            }),
        sheared: [metadata, ...packages.map(Struct.get('metadata'))].some((held) => held?.['cargo-shear'] !== undefined),
        collected: unstable.includes('gc'),
        configs,
        lock,
        inputs: [lock, posix.join(root, MANIFEST), ...(unification === 'workspace' ? packages.map(Struct.get('manifest_path')) : []), ...configs],
        toolchain,
        unification,
        compiler: ['RUSTUP_TOOLCHAIN', ...rustc, ...variables.flatMap(([scopes, keys]) => Array.cartesianWith(scopes, keys, (scope, key) => `CARGO_${scope}_${key}`.toUpperCase().replaceAll(/[-.]/gu, '_')))],
        nextest: CONFIGS.nextest.map((file) => posix.join(root, file)).filter((file) => files.has(file)),
        profiles,
        deny: Array.take(nearest(CONFIGS.deny), 1).flatMap((file) => [file, ...Array.take(nearest(CONFIGS.exceptions), 1)]),
        artifacts: [target_directory].filter(isContainedRelativePath),
    };
});

const readWorkspaces = Effect.fnUntraced(function* (manifests: readonly string[], { workspaceRoot, failures, ...workspace }: Workspace) {
    const fs = yield* FileSystem.FileSystem;
    const configured = Record.values(CONFIGS).flatMap((names) => names.map((file) => `**/${file}`));
    const environment = yield* Environment;
    const cache = yield* workspace.caching<{ readonly sources: readonly string[]; readonly workspaces: readonly CargoWorkspace[] }>({
        modules: [import.meta.url],
        extra: () => Effect.map(globbed(workspaceRoot, Array.cartesianWith(manifests.map(posix.dirname), ['src/{main,lib}.rs', '{src/bin,examples,tests,benches}/{*.rs,*/main.rs}', 'build.rs', '{README,README.md,README.txt}'], posix.join)), (laid) => [...laid, hashObject(Record.getSomes(environment)), platform, arch]),
        keep: () => failures.length === 0,
    });
    const { workspaces } = yield* cache.recall(
        hashArray([...manifests]),
        Effect.gen(function* () {
            const files = new Set([...manifests, ...(yield* globbed(workspaceRoot, configured))]);
            const sorted = manifests.toSorted((left, right) => left.split('/').length - right.split('/').length || left.localeCompare(right));
            const read = yield* Effect.reduce(
                sorted,
                (): readonly CargoWorkspace[] => [],
                (held, manifest) =>
                    held.flatMap(Struct.get('members')).map(Struct.get('manifest_path')).includes(manifest)
                        ? Effect.succeed(held)
                        : Effect.match(readWorkspace(workspaceRoot, manifest, files), {
                              onFailure: (error) => {
                                  failures.push([manifest, error]);
                                  return held;
                              },
                              onSuccess: (cargo) => [...held, cargo],
                          }),
            );
            return { sources: [...manifests, ...configured], workspaces: read };
        }),
    );
    const roots = new Map(workspaces.flatMap(({ members }) => members.map(({ root }) => [root, root] as const)));
    const scan = yield* caching<{ readonly sources: readonly string[]; readonly panicking: readonly string[] }>({ name: 'cargo-cfg.hash', modules: [import.meta.url] });
    const tested = Effect.flatMap(
        globbed(workspaceRoot, ['**/*.rs']),
        Effect.filter((file) => Effect.map(fs.readFileString(join(workspaceRoot, file)), (text) => /\bpanic\s*=\s*"/u.test(text)), { concurrency: 'unbounded' }),
    );
    const { panicking } = yield* scan.recall(
        hashArray([...roots.keys()]),
        Effect.map(tested, (files) => ({ sources: ['**/*.rs'], panicking: Array.dedupe(files.flatMap((file) => Array.fromNullishOr(findProjectForPath(file, roots)))) })),
    );
    return workspaces.map((held) => ({ ...held, members: held.members.map((crate) => ({ ...crate, strategies: panicking.includes(crate.root) ? crate.strategies : [] })) }));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { type CargoWorkspace, MANIFEST, Manifest, readWorkspaces };
