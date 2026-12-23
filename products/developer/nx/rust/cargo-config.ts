import { homedir } from 'node:os';
import { basename, dirname, isAbsolute, join, parse, posix, resolve } from 'node:path';
import process from 'node:process';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Option, Predicate, Record, Schema, String, Struct } from 'effect';
import { Toml } from 'effect/encoding';

// --- [VALUES] --------------------------------------------------------------------------

const CONFIG_FILES = ['config', 'config.toml'] as const;
const HOST_TRIPLES: Record.ReadonlyRecord<string, string> = { 'darwin:arm64': 'aarch64-apple-darwin', 'darwin:x64': 'x86_64-apple-darwin', 'linux:x64': 'x86_64-unknown-linux-gnu', 'linux:arm64': 'aarch64-unknown-linux-gnu', 'win32:x64': 'x86_64-pc-windows-msvc', 'win32:arm64': 'aarch64-pc-windows-msvc' };
const LAUNCHERS: ReadonlySet<string> = new Set(['sccache']);
const OVERRIDES = /^(?:CARGO_(?:BUILD|ENCODED|PROFILE|RESOLVER|UNSTABLE)_\w+|CARGO_INCREMENTAL|RUSTC|RUSTC_WORKSPACE_WRAPPER|RUSTDOC|RUSTDOCFLAGS|RUSTFLAGS)$/v;
const PLACEMENT = /_(?:DIR|JOBS|PATH|RUSTC_WRAPPER)$/v;
const READERS = { rustdoc: /RUSTDOC/v, run: /_RUNNER$/v };
const WRAPPERS = ['RUSTC_WRAPPER', 'CARGO_BUILD_RUSTC_WRAPPER'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const ConfigLayer = Schema.Struct({
    build: Schema.optionalKey(Schema.Struct({ 'target-dir': Schema.optionalKey(Schema.String), target: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.String)])), warnings: Schema.optionalKey(Schema.Literals(['warn', 'allow', 'deny'])) })),
    resolver: Schema.optionalKey(Schema.Struct(Struct.Record(['feature-unification', 'lockfile-path'], Schema.optionalKey(Schema.String)))),
    unstable: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)),
    env: Schema.optionalKey(Schema.Struct({ CLIPPY_CONF_DIR: Schema.optionalKey(Schema.Union([Schema.String, Schema.Struct({ value: Schema.optionalKey(Schema.String), force: Schema.optionalKey(Schema.Boolean), relative: Schema.optionalKey(Schema.Boolean) })])) })),
    registries: Schema.optionalKey(Schema.Record(Schema.String, Schema.Struct({ index: Schema.optionalKey(Schema.String) }))),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const CargoConfig = {
    files: CONFIG_FILES.map((name) => posix.join('.cargo', name)),
    environment: ['CARGO_BUILD_*', 'CARGO_ENCODED_*', 'CARGO_HOME', 'CARGO_INCREMENTAL', 'CARGO_PROFILE_*', 'CARGO_RESOLVER_*', 'CARGO_TARGET_*', 'CARGO_UNSTABLE_*', 'CLIPPY_CONF_DIR', 'RUSTC', 'RUSTC_W*', 'RUSTDOC*', 'RUSTFLAGS'] as const,
    load: Effect.fnUntraced(function* <E = never, R = never>(workspaceRoot: string, cwd: string, read: (file: string) => Effect.Effect<Option.Option<string>, E, R>, readEnv: (name: string) => Option.Option<string> = (name) => Option.liftPredicate(process.env[name] ?? '', String.isNonEmpty)) {
        const directory = resolve(workspaceRoot, cwd);
        const inside = NxWorkspace.ancestorsOrSelf(cwd).map((at) => posix.join(at, '.cargo'));
        const outside = [...NxWorkspace.ancestors(workspaceRoot).map((at) => join(at, '.cargo')), Option.getOrElse(readEnv('CARGO_HOME'), () => join(homedir(), '.cargo'))];
        const readFolder = Effect.fnUntraced(function* (folder: string) {
            const files = CONFIG_FILES.map((name) => (isAbsolute(folder) ? join : posix.join)(folder, name));
            const found = Array.head(Array.getSomes(yield* Effect.forEach(files, (file) => read(file).pipe(Effect.map(Option.map((text) => ({ file, text })))), { concurrency: 'unbounded' })));
            return yield* found.pipe(
                Option.map(({ file, text }) => NxWorkspace.decode(ConfigLayer, file, { parse: Toml.parse })(text).pipe(Effect.map((data) => ({ origin: dirname(resolve(workspaceRoot, folder)), data })))),
                Effect.transposeOption,
            );
        });
        const layers = Array.getSomes(yield* Effect.forEach(Array.dedupe([...inside, ...outside]), readFolder, { concurrency: 'unbounded' }));
        const pick = <A>(get: (data: typeof ConfigLayer.Type) => A | undefined) => Array.findFirst(layers, ({ origin, data }) => Option.map(Option.fromUndefinedOr(get(data)), (value) => ({ origin, value })));
        const pickValue = <A>(envKey: string, get: (data: typeof ConfigLayer.Type) => A | undefined) => Option.orElse(readEnv(envKey), () => Option.map(pick(get), Struct.get('value')));
        const fromDir = (at: string) => resolve(directory, at);
        const rel = (at: string) => NxWorkspace.relativize(workspaceRoot, at);
        const pickPath = (envKeys: readonly string[], get: (data: typeof ConfigLayer.Type) => string | undefined, fallback: string) =>
            rel(Option.firstSomeOf([...envKeys.map((key) => Option.map(readEnv(key), fromDir)), pick(get).pipe(Option.map(({ origin, value }) => resolve(origin, value.replaceAll('{workspace-root}', directory))))]).pipe(Option.getOrElse(() => join(directory, fallback))));
        const clippy = pick((d) => d.env?.CLIPPY_CONF_DIR).pipe(Option.map(({ origin, value }) => (Predicate.isString(value) ? { origin, value, force: false, relative: false } : { origin, value: value.value, force: value.force === true, relative: value.relative === true })));
        const layeredClippy = Option.flatMap(clippy, ({ origin, value, relative }) => Option.map(Option.fromUndefinedOr(value), (at) => resolve(relative ? origin : directory, at)));
        const unstable = Record.fromEntries(layers.toReversed().flatMap(({ data }) => Record.toEntries(data.unstable ?? {})));
        const triple = Record.get(HOST_TRIPLES, `${process.platform}:${process.arch}`);
        const stated = layers.flatMap(({ data }) => Array.fromNullishOr(data.build?.target));
        const targets = readEnv('CARGO_BUILD_TARGET').pipe(
            Option.orElse(() => Option.map(Array.head(stated), (first) => (Predicate.isString(first) ? first : stated.toReversed().flat()))),
            Option.map((value) => Array.ensure(value).map((spec) => (spec === 'host-tuple' ? Option.getOrElse(triple, () => spec) : spec))),
            Option.getOrElse(Array.empty<string>),
        );
        const scopes = [...Option.toArray(triple), ...targets].map((spec) => `CARGO_TARGET_${basename(spec, '.json').toUpperCase().replaceAll(/[\-.]/gv, '_')}_`);
        const overrides = Array.groupBy(
            [...Record.keys<string, unknown>(process.env).filter((name) => (OVERRIDES.test(name) || scopes.some((scope) => name.startsWith(scope))) && !PLACEMENT.test(name)), ...WRAPPERS.filter((name) => Option.exists(readEnv(name), (value) => !LAUNCHERS.has(parse(value).name)))].toSorted(),
            (name) => Record.findFirst(READERS, (pattern) => pattern.test(name)).pipe(Option.match({ onNone: () => 'compile', onSome: ([reader]) => reader })),
        );
        const gate = Option.getOrElse(readEnv('CARGO_UNSTABLE_FEATURE_UNIFICATION'), () => unstable['feature-unification']);
        return {
            targetDir: pickPath(['CARGO_TARGET_DIR', 'CARGO_BUILD_TARGET_DIR'], (d) => d.build?.['target-dir'], 'target'),
            lockfile: pickPath(['CARGO_RESOLVER_LOCKFILE_PATH'], (d) => d.resolver?.['lockfile-path'], 'Cargo.lock'),
            targets: Array.match(targets, {
                onEmpty: (): readonly { readonly folder: readonly string[]; readonly spec: string | undefined }[] => [{ folder: Array.empty<string>(), spec: undefined }],
                onNonEmpty: Array.map((spec): { readonly folder: readonly string[]; readonly spec: string | undefined } => ({ folder: [basename(spec, '.json')], spec })),
            }),
            installed: outside.flatMap((folder) => CONFIG_FILES.map((name) => join(folder, name))),
            overrides: (reader: keyof typeof READERS | 'compile') => (overrides[reader] ?? []).map((env) => ({ env })),
            clippyDirs: Array.getSomes(Option.exists(clippy, Struct.get('force')) ? [layeredClippy, Option.map(readEnv('CLIPPY_CONF_DIR'), fromDir)] : [Option.map(readEnv('CLIPPY_CONF_DIR'), fromDir), layeredClippy]).map(rel),
            warningsDenied: pickValue('CARGO_BUILD_WARNINGS', (d) => d.build?.warnings).pipe(Option.contains('deny')),
            unification: gate === true || gate === 'true' ? pickValue('CARGO_RESOLVER_FEATURE_UNIFICATION', (d) => d.resolver?.['feature-unification']).pipe(Option.getOrElse(() => 'selected')) : 'selected',
            registryIndex: (name: string) => pickValue(`CARGO_REGISTRIES_${String.kebabToSnake(name).toUpperCase()}_INDEX`, (d) => d.registries?.[name]?.index),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { CargoConfig };
