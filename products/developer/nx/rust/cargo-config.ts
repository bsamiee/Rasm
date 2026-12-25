import { homedir } from 'node:os';
import { basename, dirname, join, parse, resolve } from 'node:path';
import process from 'node:process';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Effect, Option, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import { Toml } from 'effect/encoding';

// --- [VALUES] --------------------------------------------------------------------------

const BASE_ENVIRONMENT = ['CARGO_BUILD_*', 'CARGO_ENCODED_*', 'CARGO_HOME', 'CARGO_INCREMENTAL', 'CARGO_PROFILE_*', 'CARGO_RESOLVER_*', 'CARGO_TARGET_*', 'CARGO_UNSTABLE_*', 'CLIPPY_CONF_DIR', 'RUSTC', 'RUSTC_BOOTSTRAP', 'RUSTC_W*', 'RUSTDOC*', 'RUSTFLAGS'] as const;
const OVERRIDES = /^(?:CARGO_(?:BUILD|ENCODED|PROFILE|RESOLVER|UNSTABLE)_\w+|CARGO_INCREMENTAL|CARGO_TARGET_.+_(?:LINKER|RUNNER|RUSTDOCFLAGS|RUSTFLAGS)|RUSTC|RUSTC_BOOTSTRAP|RUSTDOC|RUSTDOCFLAGS|RUSTFLAGS)$/v;
const PLACEMENT = /^(?:CARGO_BUILD_)?RUSTC_(?:WORKSPACE_)?WRAPPER$|^CARGO_BUILD_PIPELINING$|_(?:DIR|JOBS|PATH)$/v;
const TOOL_ENV = /^(?:CLIPPY|DYLINT|INSTA|NEXTEST|PROPTEST)_/v;
const READERS = { rustdoc: /RUSTDOC/v, run: /_RUNNER$/v } as const;
const WRAPPERS = ['rustc-wrapper', 'rustc-workspace-wrapper'] as const;
const ORIGIN = /^[^#].* # (?<file>.+)$/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Text = Schema.optionalKey(Schema.String);
const Flag = Schema.optionalKey(Schema.Boolean);
const Merged = Schema.Struct({
    build: Schema.optionalKey(Schema.Struct({ ...Struct.Record(WRAPPERS, Text), target: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.String)])), warnings: Schema.optionalKey(Schema.Literals(['warn', 'allow', 'deny'])) })),
    resolver: Schema.optionalKey(Schema.Struct(Struct.Record(['feature-unification', 'lockfile-path'], Text))),
    unstable: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)),
    env: Schema.optionalKey(Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Struct({ value: Schema.String, force: Flag, relative: Flag })]))),
    registries: Schema.optionalKey(Schema.Record(Schema.String, Schema.Struct({ index: Text }))),
    install: Schema.optionalKey(Schema.Struct({ root: Text })),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const isTransparentLauncher = (value: string) => value === '' || parse(value).name.toLowerCase() === 'sccache';

const CargoConfig = {
    read: Effect.fnUntraced(function* (workspaceRoot: string, cwd: string) {
        const readEnv = (name: string) => Option.liftPredicate(process.env[name] ?? '', String.isNonEmpty);
        const directory = resolve(workspaceRoot, cwd);
        const relativize = (path: string) => NxWorkspace.relativize(workspaceRoot, path);
        const fromDirectory = (path: string) => resolve(directory, path);
        const cargoHome = Option.match(readEnv('CARGO_HOME'), { onNone: () => join(homedir(), '.cargo'), onSome: fromDirectory });
        const configCandidates = Array.dedupe([...NxWorkspace.ancestorsOrSelf(directory).map((folder) => join(folder, '.cargo')), cargoHome]).flatMap((folder) => ['config', 'config.toml'].map((name) => join(folder, name)));
        const { stdout, subject } = yield* runProcess(['cargo', '-Zunstable-options', 'config', 'get', '--show-origin'], { cwd: directory, env: { RUSTC_BOOTSTRAP: '1' }, extendEnv: true });
        const { build, resolver, unstable, env = {}, registries, install } = yield* NxWorkspace.decode(Merged, subject, { parse: Toml.parse })(stdout);
        const lines = stdout.split('\n');
        const definingFiles = Array.dedupe(lines.flatMap((line) => Array.fromNullishOr(ORIGIN.exec(line)?.groups?.['file'])));
        const configRelative = (key: string, value: string) => resolve(Array.findFirst(lines, (line) => Option.fromNullishOr(line.startsWith(`${key} = `) ? ORIGIN.exec(line)?.groups?.['file'] : undefined)).pipe(Option.match({ onNone: () => directory, onSome: (file) => dirname(dirname(file)) })), value);
        const variableOr = <A>(variable: string, value: A | undefined) => Option.orElse(readEnv(variable), () => Option.fromUndefinedOr(value));
        const configuredPath = (variable: string, key: string, value: string | undefined) =>
            readEnv(variable).pipe(
                Option.map(fromDirectory),
                Option.orElse(() => Option.map(Option.fromUndefinedOr(value), (path) => configRelative(key, path))),
            );
        const variables = Record.map(env, (entry) => ({ force: false, relative: false, ...(Predicate.isString(entry) ? { value: entry } : entry) }));
        const clippy = Record.get(variables, 'CLIPPY_CONF_DIR');
        const configuredClippyDir = Option.map(clippy, ({ value, relative }) => (relative ? configRelative('env.CLIPPY_CONF_DIR.value', value) : fromDirectory(value)));
        const exportedClippyDir = Option.map(readEnv('CLIPPY_CONF_DIR'), fromDirectory);
        const customVariables = Record.keys(Record.filter(variables, ({ force }, name) => !force && !NxWorkspace.isMachineVariable(name) && !PLACEMENT.test(name) && !TOOL_ENV.test(name)));
        const wrappers = WRAPPERS.flatMap((key) => {
            const wrapped = Option.exists(Option.fromUndefinedOr(build?.[key]), Predicate.not(isTransparentLauncher));
            return ['', 'CARGO_BUILD_'].map((prefix) => `${prefix}${key.replaceAll('-', '_').toUpperCase()}`).filter((name) => wrapped || Option.exists(readEnv(name), Predicate.not(isTransparentLauncher)));
        });
        const overrides = Array.groupBy(Array.dedupe([...Object.keys(process.env).filter((name) => Option.isSome(readEnv(name)) && !PLACEMENT.test(name) && (OVERRIDES.test(name) || customVariables.includes(name))), ...wrappers]).toSorted(), (name) =>
            Record.findFirst(READERS, (pattern) => pattern.test(name)).pipe(Option.match({ onNone: () => 'compile', onSome: ([reader]) => reader })),
        );
        const gate = variableOr('CARGO_UNSTABLE_FEATURE_UNIFICATION', unstable?.['feature-unification']);
        const target = Option.fromUndefinedOr(build?.target);
        const requestedTargets = readEnv('CARGO_BUILD_TARGET');
        const targets = Option.exists(target, Array.isArray)
            ? Option.some([...Option.toArray(requestedTargets).flatMap((names) => names.split(/\s+/v)), ...Array.ensure(build?.target ?? [])])
            : requestedTargets.pipe(
                  Option.orElse(() => target),
                  Option.map(Array.ensure),
              );
        const host = yield* Option.exists(targets, Array.contains('host-tuple')) ? Effect.map(runProcess(['rustc', '--print', 'host-tuple'], { cwd: directory }), ({ stdout: tuple }) => tuple.trim()) : Effect.succeed('host-tuple');
        const [workspaceFiles, installed] = Array.partition(Array.dedupe([...configCandidates, ...definingFiles]), (file) => Result.fromOption(Option.liftPredicate(relativize(file), NxWorkspace.isContained), () => file));
        return {
            files: definingFiles.map(relativize).filter(NxWorkspace.isContained),
            candidates: workspaceFiles,
            installed,
            environment: Array.dedupe([...BASE_ENVIRONMENT, ...customVariables]),
            triples: ({ 'default-target': preferred, 'forced-target': forced }: { readonly 'default-target'?: string; readonly 'forced-target'?: string } = {}) =>
                Array.dedupe((forced === undefined ? Option.getOrElse(targets, () => [preferred ?? '']) : [forced]).map((name) => (name === 'host-tuple' ? host : basename(name, '.json')))),
            overrides: (reader: keyof typeof READERS | 'compile') => (overrides[reader] ?? []).map((name) => ({ env: name })),
            lockfile: configuredPath('CARGO_RESOLVER_LOCKFILE_PATH', 'resolver.lockfile-path', resolver?.['lockfile-path']?.replaceAll('{workspace-root}', directory)).pipe(
                Option.getOrElse(() => join(directory, 'Cargo.lock')),
                relativize,
            ),
            installRoot: Option.getOrElse(configuredPath('CARGO_INSTALL_ROOT', 'install.root', install?.root), () => cargoHome),
            clippyConfDir: Option.map(Option.exists(clippy, Struct.get('force')) ? configuredClippyDir : Option.orElse(exportedClippyDir, () => configuredClippyDir), relativize),
            warningsDenied: Option.contains(variableOr('CARGO_BUILD_WARNINGS', build?.warnings), 'deny'),
            unified: Option.exists(gate, (value) => value === true || value === 'true') && Option.contains(variableOr('CARGO_RESOLVER_FEATURE_UNIFICATION', resolver?.['feature-unification']), 'workspace'),
            registryIndex: (name: string) => variableOr(`CARGO_REGISTRIES_${String.kebabToSnake(name).toUpperCase()}_INDEX`, registries?.[name]?.index),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { CargoConfig };
