import { basename, dirname, join, posix, relative, resolve } from 'node:path';
import { normalizePath } from '@nx/devkit';
import { above, below, inside, Stated } from '@rasm/nx/inference';
import { runner, spawned } from '@rasm/nx/runtime';
import { Array, Cause, Config, Context, Effect, Equivalence, FileSystem, Function, Graph, Layer, Option, Predicate, pipe, Record, Result, Schema, String, UndefinedOr } from 'effect';
import { Toml } from 'effect/encoding';
import plugin from '#/package.json' with { type: 'json' };

// --- [TYPES] ---------------------------------------------------------------------------

type Reading = Effect.Success<ReturnType<typeof read>>;
type Workspace = ReturnType<typeof resolved>;
type Member = Workspace['members'][number];

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'Cargo.toml';
const LOCK = 'Cargo.lock';
const CRATE = 'nx_cargo';
const ACTIONS = `${plugin.name}/release/version-actions`;
const SETTINGS = ['.cargo/config.toml', '.cargo/config'] as const;
const TOOLCHAIN = ['rust-toolchain.toml', 'rust-toolchain'] as const;
const CONFIG = [...SETTINGS, ...TOOLCHAIN] as const;
const CLIPPY = ['.clippy.toml', 'clippy.toml'] as const;
const PROFILES = ['dev', 'release', 'test', 'bench'] as const;
const COMPILER = ['RUSTC', 'RUSTC_WRAPPER', 'RUSTC_WORKSPACE_WRAPPER', 'RUSTDOC', 'RUSTFLAGS', 'CARGO_ENCODED_RUSTFLAGS', 'RUSTDOCFLAGS', 'CARGO_ENCODED_RUSTDOCFLAGS', 'RUSTUP_TOOLCHAIN'] as const;
const KEYS = {
    BUILD: ['TARGET', 'RUSTC', 'RUSTC_WRAPPER', 'RUSTC_WORKSPACE_WRAPPER', 'RUSTDOC', 'RUSTFLAGS', 'RUSTDOCFLAGS'],
    TARGET: ['LINKER', 'RUSTFLAGS'],
    PROFILE: ['INHERITS', 'OPT_LEVEL', 'DEBUG', 'SPLIT_DEBUGINFO', 'STRIP', 'DEBUG_ASSERTIONS', 'OVERFLOW_CHECKS', 'LTO', 'PANIC', 'CODEGEN_UNITS', 'RPATH', 'TRIM_PATHS', 'CODEGEN_BACKEND'],
    RESOLVER: ['FEATURE_UNIFICATION', 'LOCKFILE_PATH'],
} as const;
const NEXTEST = '.config/nextest.toml';
const DENY = Record.map({ config: 'deny', exceptions: 'deny.exceptions' }, (stem) => [`${stem}.toml`, `.${stem}.toml`, `.cargo/${stem}.toml`, `.config/${stem}.toml`]);

// --- [MODELS] --------------------------------------------------------------------------

class Target extends Schema.Opaque<Target>()(Schema.Struct({ kind: Schema.Array(Schema.String), crate_types: Schema.Array(Schema.String), name: Schema.String, src_path: Schema.String, test: Schema.Boolean, doctest: Schema.Boolean })) {
    static readonly own = ({ kind, crate_types }: Target) => Array.makeEquivalence(Equivalence.String)(kind, crate_types);
    static readonly binary = ({ kind }: Target) => kind.includes('bin');
    static readonly example = ({ kind }: Target) => kind.includes('example');
    static readonly library = (candidate: Target) => Target.own(candidate) && !Target.binary(candidate);
}
const Package = Schema.Struct({
    name: Schema.String,
    version: Schema.String,
    manifest_path: Schema.String,
    readme: Schema.NullOr(Schema.String),
    publish: Schema.String.pipe(Schema.Array, Schema.NullOr),
    dependencies: Schema.Array(Schema.Struct({ name: Schema.String, path: Schema.optionalKey(Schema.String) })),
    targets: Schema.Array(Target),
    features: Schema.Record(Schema.String, Schema.Array(Schema.String)),
    metadata: Schema.NullOr(
        Schema.Struct({
            nx: Schema.optionalKey(
                Schema.Struct({
                    implicitDependencies: Schema.String.pipe(Schema.Array, Schema.optionalKey),
                    targets: Schema.optionalKey(Stated).annotate({
                        description: 'Target rows of [package.metadata.nx.targets], merged over the inferred targets as Nx merges the nx field of a package.json, a package.json or project.json beside the crate merging over them',
                    }),
                }),
            ),
        }),
    ),
});
const Metadata = Schema.fromJsonString(
    Schema.Struct({
        packages: Schema.Array(Package),
        workspace_root: Schema.String,
        target_directory: Schema.String,
        metadata: Schema.NullOr(Schema.Struct({ dylint: Schema.optionalKey(Schema.Struct({ libraries: Schema.Array(Schema.Struct({ path: Schema.optionalKey(Schema.String) })) })) })),
    }),
);
const Crate = Schema.Struct({ root: Schema.String, name: Schema.String }).annotate({ description: 'Workspace crate by its folder, relative to the Nx workspace root, and package name' });
const Unification = Schema.Literals(['selected', 'workspace', 'package']).annotate({ description: 'Cargo resolver.feature-unification: features unify over the packages one invocation selects, over every workspace member, or per package' });
const Table = Schema.Record(Schema.String, Schema.Unknown);
const Profiles = Schema.Struct({ profile: Schema.Record(Schema.String, Schema.Struct({ inherits: Schema.optionalKey(Schema.String), panic: Schema.optionalKey(Schema.String) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))) });
const Settings = Schema.Struct({
    env: Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Struct({ value: Schema.optionalKey(Schema.String), force: Schema.optionalKey(Schema.Boolean), relative: Schema.optionalKey(Schema.Boolean) })])).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    unstable: Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    build: Schema.Struct({ target: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.String)])) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    resolver: Schema.Struct({ 'feature-unification': Schema.optionalKey(Unification), 'lockfile-path': Schema.optionalKey(Schema.String) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
}).annotate({
    description:
        'The [env], [unstable], [build], and [resolver] tables of a Cargo configuration file, an [env] table row merging field by field across layers and yielding to the process environment unless force = true, an [env] value with relative = true, a build.target spec file, and a resolver.lockfile-path resolving against the folder holding its .cargo folder',
});

// --- [SERVICES] ------------------------------------------------------------------------

class Links extends Context.Service<Links, Map<string, ReadonlyMap<string, Member>>>()(`${plugin.name}/workspace/Links`) {
    static readonly layer = Layer.sync(Links, () => new Map());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const tokened = (file: string) => posix.join('{workspaceRoot}', file);

const nearest = (files: ReadonlySet<string>, folder: string, names: readonly string[]) => Array.findFirst(above(folder), (at) => Array.findFirst(names, (name) => Option.liftPredicate(posix.join(at, name), (file) => files.has(file))));

const parsed = (text: string, subject: string) => Effect.mapError(Effect.fromResult(Toml.parse(text)), (cause) => new Cause.UnknownError(cause, `${subject} does not read as TOML`));

const toml = <S extends Schema.Decoder<unknown>>(schema: S, file: string) =>
    FileSystem.FileSystem.use((fs) => fs.readFileString(file)).pipe(
        Effect.flatMap((text) => parsed(text, file)),
        Effect.flatMap(Schema.decodeUnknownEffect(schema)),
    );

const pinned = (cwd: string, toolchains: readonly string[]) =>
    Array.isReadonlyArrayNonEmpty(toolchains)
        ? spawned(['rustup', 'show', 'active-toolchain'], { cwd }).pipe(
              Effect.map((stdout) => pipe(stdout, String.trim, String.split(' '), Array.take(1))),
              Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())),
          )
        : Effect.succeed(Array.empty<string>());

const read = Effect.fnUntraced(function* (workspaceRoot: string, manifest: string, files: ReadonlySet<string>) {
    const metadata = yield* Effect.flatMap(spawned(['cargo', 'metadata', '--format-version', '1', '--no-deps'], { cwd: join(workspaceRoot, posix.dirname(manifest)) }), Schema.decodeEffect(Metadata));
    const root = normalizePath(relative(workspaceRoot, metadata.workspace_root)) || '.';
    const types = Array.difference(Array.dedupe(metadata.packages.flatMap(({ targets }) => targets.flatMap((target) => target.crate_types))), ['lib', 'rlib']);
    const found = (stems: readonly string[]) => above(root).flatMap((at) => stems.map((stem) => posix.join(at, stem)).filter((file) => files.has(file)));
    const settings = found(SETTINGS);
    const [{ profile }, host, toolchain, denied, layers, exported, resolving, gated, directed, relocated] = yield* Effect.all(
        [
            toml(Profiles, join(metadata.workspace_root, MANIFEST)),
            Effect.map(spawned(['rustc', '--print', 'host-tuple'], { cwd: metadata.workspace_root }), String.trim),
            pinned(metadata.workspace_root, found(TOOLCHAIN)),
            Effect.transposeOption(Option.map(nearest(files, root, DENY.config), (file) => Effect.map(toml(Table, join(workspaceRoot, file)), (tables) => ({ files: [file, ...Option.toArray(nearest(files, root, DENY.exceptions))], tables: Record.keys(tables) })))),
            Effect.forEach(settings, (file) => toml(Settings, join(workspaceRoot, file)), { concurrency: 'unbounded' }),
            Config.option(Config.String('CARGO_BUILD_TARGET')),
            Config.option(Config.Literals(Unification.literals, 'CARGO_RESOLVER_FEATURE_UNIFICATION')),
            Config.option(Config.Boolean('CARGO_UNSTABLE_FEATURE_UNIFICATION')),
            Config.option(Config.String('CLIPPY_CONF_DIR')),
            Config.option(Config.String('CARGO_RESOLVER_LOCKFILE_PATH')),
        ],
        { concurrency: 'unbounded' },
    );
    const stated = Array.findFirst(Array.zip(settings, layers), ([file, { resolver }]) => Option.map(Option.fromUndefinedOr(resolver['lockfile-path']), (at) => resolve(workspaceRoot, posix.dirname(posix.dirname(file)), at)));
    const lock = Option.map(relocated, (at) => resolve(metadata.workspace_root, at)).pipe(
        Option.orElse(() => stated),
        Option.getOrElse(() => join(metadata.workspace_root, LOCK)),
    );
    const enabled = Option.orElse(gated, () => Array.findFirst(layers, ({ unstable }) => Record.get(unstable, 'feature-unification'))).pipe(Option.contains<unknown>(true));
    const configured = Array.findFirst(Array.zip(settings, layers), ([file, layer]) => Option.map(Option.fromUndefinedOr(layer.build.target), (targets) => ({ targets: Array.ensure(targets), from: join(workspaceRoot, posix.dirname(posix.dirname(file))) })));
    const chosen = Option.map(exported, (target) => ({ targets: [target], from: metadata.workspace_root })).pipe(Option.orElse(() => configured));
    const layouts = yield* Effect.forEach(
        Option.match(chosen, { onNone: () => [{ argument: [], folder: [] }], onSome: ({ targets, from }) => targets.map((target) => ({ argument: ['--target', target.endsWith('.json') ? resolve(from, target) : target], folder: [basename(target, '.json')] })) }),
        ({ argument, folder }) => Effect.map(spawned(['rustc', ...argument, '--print', 'file-names', '--crate-name', CRATE, ...types.flatMap((type) => ['--crate-type', type]), '-'], { cwd: metadata.workspace_root }), (stdout) => ({ folder, uplifted: Record.fromEntries(Array.zip(types, String.split(stdout, '\n'))) })),
        { concurrency: 'unbounded' },
    );
    const rows = Array.getSomes(Array.zip(settings, layers).map(([file, layer]) => Option.map(Record.get(layer.env, 'CLIPPY_CONF_DIR'), (row) => ({ ...(Predicate.isString(row) ? { value: row, force: false, relative: false } : row), from: join(workspaceRoot, posix.dirname(posix.dirname(file))) }))));
    const merged = (option: 'force' | 'relative') => Array.findFirst(rows, (row) => Option.fromUndefinedOr(row[option])).pipe(Option.contains(true));
    const layered = Array.findFirst(rows, ({ value, from }) => Option.map(Option.fromUndefinedOr(value), (at) => resolve(merged('relative') ? from : metadata.workspace_root, at)));
    const inherited = Option.map(directed, (at) => resolve(metadata.workspace_root, at));
    const clippy = merged('force') ? Option.orElse(layered, () => inherited) : Option.orElse(inherited, () => layered);
    return {
        metadata,
        profile,
        host,
        toolchain,
        configs: found(CONFIG),
        lock: normalizePath(relative(workspaceRoot, lock)),
        clippy: Option.toArray(Option.map(clippy, (at) => normalizePath(relative(workspaceRoot, at)) || '.')),
        unstable: Array.dedupe(layers.flatMap(({ unstable }) => Record.keys(unstable))),
        unification: Option.orElse(resolving, () => Array.findFirst(layers, ({ resolver }) => Option.fromUndefinedOr(resolver['feature-unification']))).pipe(
            Option.filter(() => enabled),
            Option.getOrElse((): typeof Unification.Type => 'selected'),
        ),
        layouts,
        deny: Option.toArray(denied),
    };
});

const moved = ({ metadata, ...reading }: Reading, to: (at: string) => string): Reading => ({
    ...reading,
    metadata: {
        ...metadata,
        workspace_root: to(metadata.workspace_root),
        target_directory: to(metadata.target_directory),
        packages: metadata.packages.map((crate) => ({
            ...crate,
            manifest_path: to(crate.manifest_path),
            targets: crate.targets.map((target) => ({ ...target, src_path: to(target.src_path) })),
            dependencies: crate.dependencies.map((dependency) => (dependency.path === undefined ? dependency : { ...dependency, path: to(dependency.path) })),
        })),
    },
});

const placed = (workspaceRoot: string) => ({ stored: (reading: Reading) => moved(reading, (at) => relative(workspaceRoot, at)), loaded: (reading: Reading) => moved(reading, (at) => resolve(workspaceRoot, at)) });

const variable = (key: string) => key.toUpperCase().replaceAll(/[-.]/gu, '_');

const resolved = (workspaceRoot: string, { metadata, profile, host, toolchain, configs, lock, clippy, unstable, unification, layouts, deny }: Reading, files: ReadonlySet<string>) => {
    const within = (at: string) => normalizePath(relative(workspaceRoot, at)) || '.';
    const root = within(metadata.workspace_root);
    const profiles = Record.keys(Record.filter(profile, ({ inherits }) => inherits !== undefined));
    const strategy = (name: string): string => profile[name]?.panic ?? UndefinedOr.map(profile[name]?.inherits, strategy) ?? 'unwind';
    const crates = metadata.packages.map((crate) => ({ crate, root: within(dirname(crate.manifest_path)), manifest: within(crate.manifest_path), versioned: crate.version !== '0.0.0' || crate.publish === null }));
    const positions = new Map(crates.map(({ crate }, index) => [crate.name, index] as const));
    const edges = crates.flatMap(({ crate }, source) => crate.dependencies.filter(({ path: to }) => to !== undefined).flatMap(({ name }) => Array.fromNullishOr(positions.get(name)).map((target) => ({ source, target, data: undefined }))));
    const graph = Graph.fromSnapshot({ type: 'directed', nodes: crates.map((data, index) => ({ index, data })), edges: edges.map((edge, index) => ({ ...edge, index })) });
    return {
        root,
        members: crates.map((member, position) => {
            const needed = new Set(Graph.indices(Graph.dfs(graph, { start: [position] })));
            const reachable = crates.filter((_, index) => index !== position && needed.has(index));
            return {
                ...member,
                packages: reachable.map((other) => ({ root: other.root, name: other.crate.name })),
                packable: reachable.every(({ crate }) => crate.publish?.length !== 0),
                linted: Option.toArray(nearest(files, clippy[0] ?? member.root, CLIPPY)).map(tokened),
            };
        }),
        libraries: Array.filterMap(metadata.metadata?.dylint?.libraries ?? [], ({ path: at }) => Result.map(Result.fromNullishOr(at, Function.constVoid), (folder) => posix.join(root, folder))).flatMap((folder) => {
            const owned = crates.filter((member) => member.root === folder).flatMap(({ crate }) => crate.targets.map((target) => [target, posix.join(folder, normalizePath(relative(dirname(crate.manifest_path), dirname(target.src_path))))] as const));
            const [sources, others] = Array.partition(owned, ([target, at]) => (Target.library(target) ? Result.succeed(at) : Result.fail(at)));
            const found = Array.dedupe(sources);
            const included = Array.isReadonlyArrayNonEmpty(found) ? found : [folder];
            const excluded = Array.difference(Array.dedupe([...others, ...crates.map((member) => member.root).filter((nested) => folder !== '.' && below(folder)(nested))]), included);
            return [...included.map((at) => tokened(posix.join(at, '**/*'))), ...excluded.map((at) => `!${tokened(posix.join(at, '**/*'))}`)];
        }),
        configs: configs.map(tokened),
        lock,
        toolchain: toolchain.map((name) => `+${name}`),
        unification,
        unstable,
        unified: unification === 'workspace' ? crates.map(({ manifest }) => tokened(manifest)) : [],
        compiler: [
            ...COMPILER,
            ...(
                [
                    [['BUILD'], KEYS.BUILD],
                    [Array.dedupe([host, ...layouts.flatMap(({ folder }) => folder)]).map((triple) => `TARGET_${variable(triple)}`), KEYS.TARGET],
                    [[...PROFILES, ...profiles].map((name) => `PROFILE_${variable(name)}`), KEYS.PROFILE],
                    [['UNSTABLE'], unstable.map(variable)],
                    [['RESOLVER'], KEYS.RESOLVER],
                ] as const
            ).flatMap(([scopes, keys]) => Array.cartesianWith(scopes, keys, (scope, key) => `CARGO_${scope}_${key}`)),
        ],
        nextest: Option.liftPredicate(posix.join(root, NEXTEST), (file) => files.has(file)),
        profiles,
        strategies: Array.dedupeWith(['release', ...profiles], (left, right) => strategy(left) === strategy(right)).filter((name) => strategy(name) !== strategy('dev')),
        deny,
        placed: Option.map(Option.liftPredicate(metadata.target_directory, inside(workspaceRoot)), within),
        uplifted: (target: Target) => layouts.flatMap(({ folder, uplifted }) => Array.filterMap(target.crate_types, (type) => Result.map(Result.fromNullishOr(uplifted[type], Function.constVoid), (file) => ({ folder, file: file.replace(CRATE, target.name) })))),
    };
};

const workspaces = (workspaceRoot: string, manifests: readonly string[], files: ReadonlySet<string>) =>
    Effect.reduce(
        manifests.toSorted((left, right) => left.split('/').length - right.split('/').length || left.localeCompare(right)),
        (): readonly Result.Result<Reading, [string, Error]>[] => [],
        (done, manifest) =>
            done.some((reading) => Result.isSuccess(reading) && reading.success.metadata.packages.some(({ manifest_path }) => normalizePath(relative(workspaceRoot, manifest_path)) === manifest))
                ? Effect.succeed(done)
                : Effect.map(Effect.result(Effect.mapError(read(workspaceRoot, manifest, files), (error): [string, Error] => [manifest, error])), (reading) => [...done, reading]),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const run = runner(Links.layer);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ACTIONS, CLIPPY, CONFIG, Crate, DENY, Links, MANIFEST, type Member, NEXTEST, parsed, placed, type Reading, resolved, run, Table, Target, tokened, toml, Unification, type Workspace, workspaces };
