import { homedir } from 'node:os';
import { dirname, join, parse, resolve } from 'node:path';
import process from 'node:process';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Option, Predicate, Record, Result, Schema, String, Struct, flow } from 'effect';
import { Toml } from 'effect/encoding';

// --- [VALUES] --------------------------------------------------------------------------

const BASE_ENVIRONMENT = ['CARGO_BUILD_*', 'CARGO_ENCODED_*', 'CARGO_HOME', 'CARGO_INCREMENTAL', 'CARGO_PROFILE_*', 'CARGO_RESOLVER_*', 'CARGO_TARGET_*', 'CARGO_UNSTABLE_*', 'CLIPPY_CONF_DIR', 'RUSTC', 'RUSTC_BOOTSTRAP', 'RUSTC_W*', 'RUSTDOC*', 'RUSTFLAGS'] as const;
const OVERRIDES = /^(?:CARGO_(?:BUILD|ENCODED|PROFILE|RESOLVER|UNSTABLE)_\w+|CARGO_INCREMENTAL|CARGO_TARGET_.+_(?:LINKER|RUNNER|RUSTDOCFLAGS|RUSTFLAGS)|RUSTC|RUSTC_BOOTSTRAP|RUSTDOC|RUSTDOCFLAGS|RUSTFLAGS)$/v;
const PLACEMENT = /^(?:CARGO_BUILD_)?RUSTC_(?:WORKSPACE_)?WRAPPER$|^CARGO_BUILD_PIPELINING$|_(?:DIR|JOBS|PATH)$/v;
const TOOL_ENV = /^(?:CLIPPY|DYLINT|INSTA|NEXTEST|PROPTEST)_/v;
const READERS = { rustdoc: /RUSTDOC/v, run: /_RUNNER$/v } as const;
const WRAPPERS = ['rustc-wrapper', 'rustc-workspace-wrapper'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Text = Schema.optionalKey(Schema.String);
const Flag = Schema.optionalKey(Schema.Boolean);
const ConfigLayer = Schema.Struct({
    build: Schema.optionalKey(Schema.Struct({ ...Struct.Record(WRAPPERS, Text), target: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.String)])), warnings: Schema.optionalKey(Schema.Literals(['warn', 'allow', 'deny'])) })),
    resolver: Schema.optionalKey(Schema.Struct(Struct.Record(['feature-unification', 'lockfile-path'], Text))),
    unstable: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)),
    env: Schema.optionalKey(Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Struct({ value: Schema.String, force: Flag, relative: Flag })]))),
    registries: Schema.optionalKey(Schema.Record(Schema.String, Schema.Struct({ index: Text }))),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const isTransparentLauncher = (value: string) => value === '' || parse(value).name.toLowerCase() === 'sccache';

const CargoConfig = {
    load: Effect.fnUntraced(function* <E = never, R = never>(workspaceRoot: string, cwd: string, read: (file: string) => Effect.Effect<Option.Option<string>, E, R>, readEnv: (name: string) => Option.Option<string> = (name) => Option.liftPredicate(process.env[name] ?? '', String.isNonEmpty), startDir: string = cwd) {
        const directory = resolve(workspaceRoot, cwd);
        const relativize = (at: string) => NxWorkspace.relativize(workspaceRoot, at);
        const fromDirectory = (at: string) => resolve(directory, at);
        const cargoHome = Option.match(readEnv('CARGO_HOME'), { onNone: () => join(homedir(), '.cargo'), onSome: fromDirectory });
        const folders = Array.dedupe([...NxWorkspace.ancestorsOrSelf(resolve(workspaceRoot, startDir)).map((at) => join(at, '.cargo')), cargoHome]);
        const probes = Array.cartesianWith(folders, ['config', 'config.toml'], (folder, name) => ({ folder, file: Option.getOrElse(Option.liftPredicate(relativize(join(folder, name)), NxWorkspace.isContained), () => join(folder, name)) }));
        const found = yield* Effect.forEach(probes, ({ folder, file }) => read(file).pipe(Effect.flatMap(flow(Option.map(NxWorkspace.decode(ConfigLayer, file, { parse: Toml.parse })), Effect.transposeOption)), Effect.map(Option.map((data) => ({ folder, file, origin: dirname(folder), data })))), {
            concurrency: 'unbounded',
        });
        const layers = Array.dedupeWith(Array.getSomes(found), (left, right) => left.folder === right.folder);
        const nearest = <A>(get: (layer: (typeof layers)[number]) => A | undefined) => Array.findFirst(layers, (layer) => Option.fromUndefinedOr(get(layer)));
        const stated = <A>(variable: string, get: (data: typeof ConfigLayer.Type) => A | undefined) => Option.orElse(readEnv(variable), () => nearest(({ data }) => get(data)));
        const lockfile = readEnv('CARGO_RESOLVER_LOCKFILE_PATH').pipe(
            Option.map(fromDirectory),
            Option.orElse(() => nearest(({ origin, data: { resolver } }) => (resolver?.['lockfile-path'] === undefined ? undefined : resolve(origin, resolver['lockfile-path'].replaceAll('{workspace-root}', directory))))),
        );
        const variables = Record.fromEntries(layers.toReversed().flatMap(({ origin, data }) => Record.toEntries(data.env ?? {}).map(([name, entry]) => [name, { origin, force: false, relative: false, ...(Predicate.isString(entry) ? { value: entry } : entry) }] as const)));
        const clippy = Record.get(variables, 'CLIPPY_CONF_DIR');
        const configured = Option.map(clippy, ({ origin, value, relative }) => (relative ? resolve(origin, value) : fromDirectory(value)));
        const exported = Option.map(readEnv('CLIPPY_CONF_DIR'), fromDirectory);
        const custom = Record.keys(Record.filter(variables, ({ force }, name) => !force && !NxWorkspace.isMachineVariable(name) && !PLACEMENT.test(name) && !TOOL_ENV.test(name)));
        const wrappers = WRAPPERS.flatMap((key) => {
            const wrapped = Option.exists(
                nearest(({ data }) => data.build?.[key]),
                Predicate.not(isTransparentLauncher),
            );
            return ['', 'CARGO_BUILD_'].map((prefix) => `${prefix}${key.replaceAll('-', '_').toUpperCase()}`).filter((name) => wrapped || Option.exists(readEnv(name), Predicate.not(isTransparentLauncher)));
        });
        const overrides = Array.groupBy(Array.dedupe([...Object.keys(process.env).filter((name) => Option.isSome(readEnv(name)) && !PLACEMENT.test(name) && (OVERRIDES.test(name) || custom.includes(name))), ...wrappers]).toSorted(), (name) =>
            Record.findFirst(READERS, (pattern) => pattern.test(name)).pipe(Option.match({ onNone: () => 'compile', onSome: ([reader]) => reader })),
        );
        const gate = stated('CARGO_UNSTABLE_FEATURE_UNIFICATION', ({ unstable }) => unstable?.['feature-unification']);
        const [contained, installed] = Array.partition(
            probes.map(({ file }) => file),
            (file) => (NxWorkspace.isContained(file) ? Result.succeed(file) : Result.fail(file)),
        );
        return {
            files: layers.map(({ file }) => file).filter(NxWorkspace.isContained),
            candidates: contained,
            installed,
            environment: Array.dedupe([...BASE_ENVIRONMENT, ...custom]),
            triples: Option.match(
                stated('CARGO_BUILD_TARGET', ({ build }) => build?.target),
                { onNone: () => [''], onSome: Array.ensure },
            ).map((triple) => (triple === 'host-tuple' ? '*' : parse(triple).name)),
            overrides: (reader: keyof typeof READERS | 'compile') => (overrides[reader] ?? []).map((env) => ({ env })),
            lockfile: lockfile.pipe(
                Option.getOrElse(() => join(directory, 'Cargo.lock')),
                relativize,
            ),
            clippyDir: Option.map(Option.exists(clippy, Struct.get('force')) ? configured : Option.orElse(exported, () => configured), relativize),
            warningsDenied: Option.contains(
                stated('CARGO_BUILD_WARNINGS', ({ build }) => build?.warnings),
                'deny',
            ),
            unified:
                Option.exists(gate, (value) => value === true || value === 'true') &&
                Option.contains(
                    stated('CARGO_RESOLVER_FEATURE_UNIFICATION', ({ resolver }) => resolver?.['feature-unification']),
                    'workspace',
                ),
            registryIndex: (name: string) => stated(`CARGO_REGISTRIES_${String.kebabToSnake(name).toUpperCase()}_INDEX`, ({ registries }) => registries?.[name]?.index),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { CargoConfig };
