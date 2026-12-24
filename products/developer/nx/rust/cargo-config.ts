import { homedir } from 'node:os';
import { basename, dirname, join, parse, posix, resolve } from 'node:path';
import process from 'node:process';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Option, Predicate, Record, Schema, String, Struct } from 'effect';
import { Toml } from 'effect/encoding';

// --- [VALUES] --------------------------------------------------------------------------

const BASE_ENVIRONMENT = ['CARGO_BUILD_*', 'CARGO_ENCODED_*', 'CARGO_HOME', 'CARGO_INCREMENTAL', 'CARGO_PROFILE_*', 'CARGO_RESOLVER_*', 'CARGO_TARGET_*', 'CARGO_UNSTABLE_*', 'CLIPPY_CONF_DIR', 'RUSTC', 'RUSTC_BOOTSTRAP', 'RUSTC_W*', 'RUSTDOC*', 'RUSTFLAGS'] as const;
const CONFIG_FILES = ['config', 'config.toml'] as const;
const LAUNCHERS: ReadonlySet<string> = new Set(['sccache']);
const OVERRIDES = /^(?:CARGO_(?:BUILD|ENCODED|PROFILE|RESOLVER|UNSTABLE)_\w+|CARGO_INCREMENTAL|CARGO_TARGET_.+_(?:LINKER|RUNNER|RUSTDOCFLAGS|RUSTFLAGS)|RUSTC|RUSTC_BOOTSTRAP|RUSTDOC|RUSTDOCFLAGS|RUSTFLAGS)$/v;
const PLACEMENT = /^(?:CARGO_BUILD_)?RUSTC_(?:WORKSPACE_)?WRAPPER$|^CARGO_BUILD_PIPELINING$|_(?:DIR|JOBS|PATH)$/v;
const TOOL_ENV = /^(?:CLIPPY|DYLINT|INSTA|NEXTEST|PROPTEST)_/v;
const READERS = { rustdoc: /RUSTDOC/v, run: /_RUNNER$/v } as const;
const WRAPPER_SLOTS = [
    { env: ['RUSTC_WRAPPER', 'CARGO_BUILD_RUSTC_WRAPPER'], key: 'rustc-wrapper' },
    { env: ['RUSTC_WORKSPACE_WRAPPER', 'CARGO_BUILD_RUSTC_WORKSPACE_WRAPPER'], key: 'rustc-workspace-wrapper' },
] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const OptStr = Schema.optionalKey(Schema.String);
const OptBool = Schema.optionalKey(Schema.Boolean);
const EnvEntry = Schema.Union([Schema.String, Schema.Struct({ value: OptStr, force: OptBool, relative: OptBool })]);
const ConfigLayer = Schema.Struct({
    build: Schema.optionalKey(Schema.Struct({ ...Struct.Record(['target-dir', 'rustc-wrapper', 'rustc-workspace-wrapper'], OptStr), target: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.String)])), warnings: Schema.optionalKey(Schema.Literals(['warn', 'allow', 'deny'])) })),
    resolver: Schema.optionalKey(Schema.Struct(Struct.Record(['feature-unification', 'lockfile-path'], OptStr))),
    unstable: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)),
    env: Schema.optionalKey(Schema.Record(Schema.String, EnvEntry)),
    registries: Schema.optionalKey(Schema.Record(Schema.String, Schema.Struct({ index: OptStr }))),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const isTransparentLauncher = (value: string) => value === '' || LAUNCHERS.has(parse(value).name.toLowerCase());

const CargoConfig = {
    load: Effect.fnUntraced(function* <E = never, R = never>(workspaceRoot: string, cwd: string, read: (file: string) => Effect.Effect<Option.Option<string>, E, R>, readEnv: (name: string) => Option.Option<string> = (name) => Option.liftPredicate(process.env[name] ?? '', String.isNonEmpty), startDir: string = cwd) {
        const directory = resolve(workspaceRoot, cwd);
        const rel = (at: string) => NxWorkspace.relativize(workspaceRoot, at);
        const probe = (abs: string) => {
            const relativeFolder = rel(abs);
            const contained = NxWorkspace.isContained(relativeFolder);
            return { abs, contained, files: CONFIG_FILES.map((name) => (contained ? posix.join(relativeFolder, name) : join(abs, name))) };
        };
        const cargoHome = Option.match(readEnv('CARGO_HOME'), { onNone: () => join(homedir(), '.cargo'), onSome: (at) => resolve(directory, at) });
        const folders = Array.dedupeWith([...NxWorkspace.ancestorsOrSelf(startDir).map((at) => probe(resolve(workspaceRoot, at, '.cargo'))), ...[...NxWorkspace.ancestors(workspaceRoot).map((at) => join(at, '.cargo')), cargoHome].map((at) => probe(resolve(at)))], (left, right) => left.abs === right.abs);
        const readFolder = Effect.fnUntraced(function* ({ abs, contained, files }: (typeof folders)[number]) {
            const found = Array.head(Array.getSomes(yield* Effect.forEach(files, (file) => read(file).pipe(Effect.map(Option.map((text) => ({ file, text })))), { concurrency: 'unbounded' })));
            const origin = basename(abs) === '.cargo' ? dirname(abs) : abs;
            return yield* found.pipe(
                Option.map(({ file, text }) => NxWorkspace.decode(ConfigLayer, file, { parse: Toml.parse })(text).pipe(Effect.map((data) => ({ file, contained, origin, data })))),
                Effect.transposeOption,
            );
        });
        const layers = Array.getSomes(yield* Effect.forEach(folders, readFolder, { concurrency: 'unbounded' }));
        const pick = <A>(get: (data: typeof ConfigLayer.Type) => A | undefined) => Array.findFirst(layers, ({ origin, data }) => Option.map(Option.fromUndefinedOr(get(data)), (value) => ({ origin, value })));
        const pickValue = <A>(envKey: string, get: (data: typeof ConfigLayer.Type) => A | undefined) => Option.orElse(readEnv(envKey), () => Option.map(pick(get), Struct.get('value')));
        const fromDir = (at: string) => resolve(directory, at);
        const pickPath = (envKeys: readonly string[], get: (data: typeof ConfigLayer.Type) => string | undefined, fallback: string) =>
            rel(Option.firstSomeOf([...envKeys.map((key) => Option.map(readEnv(key), fromDir)), pick(get).pipe(Option.map(({ origin, value }) => resolve(origin, value.replaceAll('{workspace-root}', directory))))]).pipe(Option.getOrElse(() => join(directory, fallback))));
        const clippy = pick((d) => d.env?.['CLIPPY_CONF_DIR']).pipe(Option.map(({ origin, value }) => (Predicate.isString(value) ? { origin, value, force: false, relative: false } : { origin, value: value.value, force: value.force === true, relative: value.relative === true })));
        const layeredClippy = Option.flatMap(clippy, ({ origin, value, relative }) => Option.map(Option.fromUndefinedOr(value), (at) => resolve(relative ? origin : directory, at)));
        const unstable = Record.fromEntries(layers.toReversed().flatMap(({ data }) => Record.toEntries(data.unstable ?? {})));
        const gate = Option.getOrElse(readEnv('CARGO_UNSTABLE_FEATURE_UNIFICATION'), () => unstable['feature-unification']);
        const statedTargets = layers.flatMap(({ data }) => Array.fromNullishOr(data.build?.target));
        const targetFolders = readEnv('CARGO_BUILD_TARGET').pipe(
            Option.map(Array.of),
            Option.orElse(() =>
                Option.map(Array.head(statedTargets), (first) =>
                    Predicate.isString(first)
                        ? [first]
                        : Array.dedupe(
                              Array.takeWhile(statedTargets, (value): value is readonly string[] => !Predicate.isString(value))
                                  .toReversed()
                                  .flat(),
                          ),
                ),
            ),
            Option.filter(Array.isReadonlyArrayNonEmpty<string>),
            Option.match({ onNone: () => [''], onSome: Array.map((spec) => (spec === 'host-tuple' ? '*' : basename(spec, '.json'))) }),
        );
        const envEntries = Record.fromEntries(layers.toReversed().flatMap(({ data }) => Record.toEntries(data.env ?? {})));
        const customEnv = Record.keys(envEntries).filter((name) => {
            const entry = envEntries[name];
            return (!Predicate.isObject(entry) || entry.force !== true) && !NxWorkspace.isMachineVariable(name) && !PLACEMENT.test(name) && !TOOL_ENV.test(name);
        });
        const wrapperOverrides = WRAPPER_SLOTS.flatMap(({ env, key }) => {
            const configuredCustom = Option.exists(
                pick((d) => d.build?.[key]),
                ({ value }) => !isTransparentLauncher(value),
            );
            return configuredCustom ? env : env.filter((name) => Option.exists(readEnv(name), (value) => !isTransparentLauncher(value)));
        });
        const overrides = Array.groupBy(Array.dedupe([...Object.keys(process.env).filter((name) => Option.isSome(readEnv(name)) && !PLACEMENT.test(name) && (OVERRIDES.test(name) || customEnv.includes(name))), ...wrapperOverrides]).toSorted(), (name) =>
            Record.findFirst(READERS, (pattern) => pattern.test(name)).pipe(Option.match({ onNone: () => 'compile', onSome: ([reader]) => reader })),
        );
        return {
            files: layers.flatMap(({ file, contained }) => (contained ? [file] : [])),
            candidates: folders.filter(Struct.get('contained')).flatMap(Struct.get('files')),
            installed: folders.filter(({ contained }) => !contained).flatMap(Struct.get('files')),
            environment: Array.dedupe([...BASE_ENVIRONMENT, ...customEnv]),
            overrides: (reader: keyof typeof READERS | 'compile') => (overrides[reader] ?? []).map((env) => ({ env })),
            targetDir: pickPath(['CARGO_TARGET_DIR', 'CARGO_BUILD_TARGET_DIR'], (d) => d.build?.['target-dir'], 'target'),
            lockfile: pickPath(['CARGO_RESOLVER_LOCKFILE_PATH'], (d) => d.resolver?.['lockfile-path'], 'Cargo.lock'),
            targetFolders,
            clippyDirs: Array.getSomes(Option.exists(clippy, Struct.get('force')) ? [layeredClippy, Option.map(readEnv('CLIPPY_CONF_DIR'), fromDir)] : [Option.map(readEnv('CLIPPY_CONF_DIR'), fromDir), layeredClippy]).map(rel),
            warningsDenied: pickValue('CARGO_BUILD_WARNINGS', (d) => d.build?.warnings).pipe(Option.contains('deny')),
            unification: gate === true || gate === 'true' ? pickValue('CARGO_RESOLVER_FEATURE_UNIFICATION', (d) => d.resolver?.['feature-unification']).pipe(Option.getOrElse(() => 'selected')) : 'selected',
            registryIndex: (name: string) => pickValue(`CARGO_REGISTRIES_${String.kebabToSnake(name).toUpperCase()}_INDEX`, (d) => d.registries?.[name]?.index),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { CargoConfig };
