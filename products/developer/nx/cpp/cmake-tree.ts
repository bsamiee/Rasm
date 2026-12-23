import { type } from 'node:os';
import { basename, delimiter, dirname, isAbsolute, join, posix, resolve } from 'node:path';
import process, { arch, platform } from 'node:process';
import { parseArgs } from 'node:util';
import { hashArray } from '@nx/devkit';
import { hashFile, hashObject } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { Reach } from '@rasm/nx/reach';
import { Runtime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Bytes, Cause, Data, Effect, FileSystem, Function, identity, Match, Option, Order, type PlatformError, Predicate, Record, Result, Schema, SchemaTransformation, Sink, String, Struct } from 'effect';
import { CMakeLists } from '#/cmake-lists';

// --- [VALUES] --------------------------------------------------------------------------

const CLIENT = `client-${basename(NxWorkspace.readPackageManifest(import.meta.url).name)}`;
const UNBOUNDED = { concurrency: 'unbounded' } as const;
const STEPS = ['configure', 'build', 'test', 'package'] as const;
const MACRO = /\$(?<ns>p?env|vendor)?\{(?<name>[^\}]+)\}/gv;
const ENV_REF = /\$(?<kind>p?env)\{(?<name>\w+)\}/gv;
const APP_RUNTIME = /\.app\/Contents\/+(?:Frameworks|MacOS)(?:["\/;]|$)/v;
const OVERLAYS = { 'overlay-ports': 'VCPKG_OVERLAY_PORTS', 'overlay-triplets': 'VCPKG_OVERLAY_TRIPLETS' } as const;
const HOST_SYSTEM = '${hostSystemName}';
const VCPKG_CACHES = ['VCPKG_DEFAULT_BINARY_CACHE', 'VCPKG_DOWNLOADS', 'X_VCPKG_REGISTRIES_CACHE'] as const;
const TIDY_VARIABLES = ['CMAKE_C_CLANG_TIDY', 'CMAKE_CXX_CLANG_TIDY', 'CMAKE_OBJC_CLANG_TIDY', 'CMAKE_OBJCXX_CLANG_TIDY'] as const;
const NINJA = { NINJA_STATUS: '[%f/%t] ' } as const;
const BENCHMARK_TARGETS = new Set(['benchmark::benchmark', 'benchmark::benchmark_main']);

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ALIASES]

type Step = (typeof STEPS)[number];
type Condition =
    | { readonly type: 'const'; readonly value: boolean }
    | { readonly type: 'equals' | 'notEquals'; readonly lhs: string; readonly rhs: string }
    | { readonly type: 'inList' | 'notInList'; readonly string: string; readonly list: readonly string[] }
    | { readonly type: 'matches' | 'notMatches'; readonly string: string; readonly regex: string }
    | { readonly type: 'anyOf'; readonly conditions: readonly Condition[] }
    | { readonly type: 'allOf'; readonly conditions: readonly Condition[] }
    | { readonly type: 'not'; readonly condition: Condition };
type PresetEntry = { readonly preset: typeof Preset.Type; readonly fileDir: string; readonly version: number };

// --- [SCHEMAS]

const optBool = Schema.optionalKey(Schema.Boolean);
const optStr = Schema.optionalKey(Schema.String);
const Paths = Schema.Struct({ path: Schema.String }).pipe(Schema.Array, Schema.optionalKey);
const SourceFile = Schema.Struct({ path: Schema.String, isGenerated: optBool, fileSetIndexes: Schema.Int.pipe(Schema.Array, Schema.optionalKey) });
const SourceFiles = SourceFile.pipe(Schema.Array, Schema.optionalKey);
const DepRef = Schema.Struct({ id: optStr, backtrace: Schema.optionalKey(Schema.Int) }).pipe(Schema.Array, Schema.optionalKey);

const Const = Schema.Struct({ type: Schema.Literal('const'), value: Schema.Boolean });
const cond = Schema.suspend((): Schema.Decoder<Condition> => Condition);
const Condition = Schema.Union([
    Schema.Union([Schema.Boolean, Const]).pipe(Schema.decodeTo(Const, SchemaTransformation.transform({ decode: (v) => (Predicate.isBoolean(v) ? Const.make({ type: 'const', value: v }) : v), encode: identity }))),
    Schema.Struct({ type: Schema.Literals(['equals', 'notEquals']), ...Struct.Record(['lhs', 'rhs'], Schema.String) }),
    Schema.Struct({ type: Schema.Literals(['inList', 'notInList']), string: Schema.String, list: Schema.Array(Schema.String) }),
    Schema.Struct({ type: Schema.Literals(['matches', 'notMatches']), ...Struct.Record(['string', 'regex'], Schema.String) }),
    Schema.Struct({ type: Schema.Literal('anyOf'), conditions: Schema.Array(cond) }),
    Schema.Struct({ type: Schema.Literal('allOf'), conditions: Schema.Array(cond) }),
    Schema.Struct({ type: Schema.Literal('not'), condition: cond }),
]);

const CacheValue = Schema.Union([Schema.String, Schema.Boolean]);
const Preset = Schema.StructWithRest(
    Schema.Struct({
        name: Schema.String,
        ...Struct.Record(['hidden', 'inheritConfigureEnvironment'], optBool),
        ...Struct.Record(['generator', 'binaryDir', 'configurePreset', 'toolchainFile'], optStr),
        cacheVariables: Schema.Record(Schema.String, Schema.NullOr(Schema.Union([CacheValue, Schema.Struct({ value: CacheValue, type: optStr })]))).pipe(Schema.optionalKey),
        jobs: Schema.optionalKey(Schema.Int),
        execution: Schema.optionalKey(Schema.StructWithRest(Schema.Struct({ jobs: Schema.optionalKey(Schema.Union([Schema.Int, Schema.Literal('')])) }), [Schema.Record(Schema.String, Schema.Unknown)])),
        inherits: Schema.Union([Schema.String, Schema.Array(Schema.String)]).pipe(Schema.optionalKey),
        environment: Schema.Record(Schema.String, Schema.NullOr(Schema.String)).pipe(Schema.optionalKey),
        condition: Condition.pipe(Schema.NullOr, Schema.optionalKey),
    }),
    [Schema.Record(Schema.String, Schema.Unknown)],
);
const Presets = Schema.fromJsonString(
    Schema.Struct({
        version: Schema.optionalKey(Schema.Int),
        include: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        ...Struct.Record(['configurePresets', 'buildPresets', 'testPresets', 'packagePresets'], Preset.pipe(Schema.Array, Schema.optionalKey)),
        workflowPresets: Schema.Struct({ name: Schema.String, steps: Schema.NonEmptyArray(Schema.Struct({ type: Schema.Literals(STEPS), name: Schema.String })) }).pipe(Schema.Array, Schema.optionalKey),
    }),
);

const RecordFile = Schema.fromJsonString(Schema.Struct({ ...Struct.Record(['preset', 'folder', 'basis'], Schema.String), stamp: optStr }));
const encodeRecord = Schema.encodeEffect(RecordFile);
const TargetRef = Schema.Struct({ jsonFile: Schema.String, projectIndex: Schema.Int });
const Codemodel = Schema.fromJsonString(
    Schema.Struct({
        paths: Schema.Struct(Struct.Record(['source', 'build'], Schema.String)),
        configurations: Schema.NonEmptyArray(
            Schema.Struct({
                directories: Schema.Array(Schema.Struct({ ...Struct.Record(['source', 'build'], Schema.String), hasInstallRule: optBool })),
                projects: Schema.Array(Schema.Struct({ name: Schema.String, directoryIndexes: Schema.Array(Schema.Int) })),
                targets: Schema.Array(TargetRef),
                abstractTargets: TargetRef.pipe(Schema.Array, Schema.optionalKey),
            }),
        ),
    }),
);
const Target = Schema.fromJsonString(
    Schema.Struct({
        ...Struct.Record(['id', 'name'], Schema.String),
        type: optStr,
        ...Struct.Record(['abstract', 'imported'], optBool),
        backtrace: Schema.optionalKey(Schema.Int),
        backtraceGraph: Schema.Struct({ nodes: Schema.Array(Schema.Struct({ file: Schema.Int, ...Struct.Record(['command', 'parent'], Schema.optionalKey(Schema.Int)) })), files: Schema.Array(Schema.String) }),
        paths: Schema.optionalKey(Schema.Struct({ build: Schema.String })),
        artifacts: Paths,
        compileGroups: Schema.Struct({ language: Schema.String, includes: Paths }).pipe(Schema.Array, Schema.optionalKey),
        interfaceIncludes: Paths,
        fileSets: Schema.Struct({ name: Schema.String, type: optStr, visibility: Schema.Literals(['PRIVATE', 'PUBLIC', 'INTERFACE']), sources: SourceFiles }).pipe(Schema.Array, Schema.optionalKey),
        link: Schema.optionalKey(Schema.Struct({ commandFragments: Schema.Struct(Struct.Record(['fragment', 'role'], Schema.String)).pipe(Schema.Array, Schema.optionalKey) })),
        ...Struct.Record(['linkLibraries', 'interfaceLinkLibraries', 'compileDependencies', 'interfaceCompileDependencies', 'objectDependencies', 'orderDependencies', 'dependencies'], DepRef),
        ...Struct.Record(['sources', 'interfaceSources'], SourceFiles),
    }),
);
const CMakeFiles = Schema.fromJsonString(
    Schema.Struct({ inputs: Schema.Array(Schema.Struct({ path: Schema.String, ...Struct.Record(['isGenerated', 'isCMake'], optBool) })), globsDependent: Schema.Struct({ expression: Schema.String, recurse: optBool, relative: optStr, paths: Schema.Array(Schema.String) }).pipe(Schema.Array, Schema.optionalKey) }),
);
const Toolchains = Schema.fromJsonString(Schema.Struct({ toolchains: Schema.Array(Schema.Struct({ language: Schema.String })) }));
const Cache = Schema.fromJsonString(Schema.Struct({ entries: Schema.Array(Schema.Struct(Struct.Record(['name', 'value'], Schema.String))) }));
const Queries = { 'codemodel-v2': Codemodel, 'cmakeFiles-v1': CMakeFiles, 'toolchains-v1': Toolchains, 'cache-v2': Cache };
const Index = Schema.fromJsonString(Schema.Struct({ reply: Schema.Struct({ [CLIENT]: Schema.Struct(Struct.Record(Struct.keys(Queries), Schema.Struct({ jsonFile: Schema.String }))).pipe(Schema.optionalKey) }) }));
const Overlays = Schema.Struct(Record.map(OVERLAYS, () => Schema.String.pipe(Schema.Array, Schema.optionalKey)));
const Dependencies = Schema.Array(Schema.Union([Schema.String, Schema.Struct({ name: Schema.String, platform: optStr })])).pipe(Schema.optionalKey);
const Registries = Schema.fromJsonString(
    Schema.Struct({
        ...Overlays.fields,
        ...Struct.Record(['configuration', 'vcpkg-configuration'], Schema.optionalKey(Overlays)),
        dependencies: Dependencies,
        'default-features': Schema.Array(Schema.String).pipe(Schema.optionalKey),
        features: Schema.Record(Schema.String, Schema.Struct({ dependencies: Dependencies })).pipe(Schema.optionalKey),
    }),
);
const Port = Schema.fromJsonString(Schema.Struct({ name: Schema.String }));

// --- [CONFIGURATION]

class CMakeTree extends Data.Class<{ readonly workspaceRoot: string; readonly tree: string }> {
    static readonly identity = ['CMAKE_SYSTEM_ENVIRONMENT_ID'] as const;
    static readonly PresetStep = Schema.Struct({ configure: Schema.String.annotate({ description: 'Configure preset run first' }), build: Schema.Array(Schema.String).check(Schema.isMinLength(1)).pipe(Schema.optionalKey).annotate({ description: 'cmake --build preset or folder for the targets of the project' }) });

    static steps(output: string) {
        return output.split(/(?=^\[\d+\/\d+\] )/mv).flatMap((text) => Array.fromNullishOr(/^\[\d+\/\d+\] (?<name>.*)/v.exec(text)?.groups?.['name']).map((name) => ({ name, text, failed: /^FAILED: /mv.test(text) })));
    }

    get records() {
        return NxWorkspace.dataDirectory(this.workspaceRoot, 'cpp', hashArray([join(this.workspaceRoot, this.tree)]));
    }

    get presets() {
        return readPresets(this.workspaceRoot, this.tree, this.records);
    }

    reply(folder: string) {
        const { workspaceRoot, tree } = this;
        const cwd = join(workspaceRoot, tree);
        const retry = (located: Effect.Success<ReturnType<typeof locate>>): ReturnType<typeof loadReply> =>
            loadReply(workspaceRoot, cwd, located).pipe(
                Effect.catchReason('PlatformError', 'NotFound', (_, missing) =>
                    locate(folder).pipe(
                        Effect.filterOrFail(
                            ({ index }) => index !== located.index,
                            () => missing,
                        ),
                        Effect.flatMap(retry),
                    ),
                ),
            );
        return Effect.flatMap(locate(folder), retry);
    }

    prune(declared: ReadonlySet<string>) {
        const { records, workspaceRoot } = this;
        return Effect.gen({ self: this }, function* () {
            const fs = yield* FileSystem.FileSystem;
            const orphaned = yield* Effect.forEach(
                (yield* NxWorkspace.list(records)).filter((entry) => entry.endsWith('.json')),
                (entry) =>
                    NxWorkspace.decodeFile(RecordFile, entry, { root: records }).pipe(
                        Effect.flatMap(({ preset, folder }) =>
                            fs.exists(folder).pipe(
                                Effect.filterOrFail(identity),
                                Effect.andThen(
                                    declared.has(preset)
                                        ? Effect.succeedNone
                                        : this.reply(folder).pipe(
                                              Effect.map(Struct.get('cachePatterns')),
                                              Effect.orElseSucceed(Array.empty<string>),
                                              Effect.map((cachePatterns) => Option.some({ folder: NxWorkspace.relativize(workspaceRoot, folder), cachePatterns })),
                                          ),
                                ),
                            ),
                        ),
                        Effect.catch(() => Effect.as(fs.remove(join(records, entry), { force: true }), Option.none())),
                    ),
                UNBOUNDED,
            );
            return Array.getSomes(orphaned);
        });
    }

    configure(preset: string, requested?: readonly string[]) {
        const words = requested ?? [];
        const { workspaceRoot, tree, presets } = this;
        const cwd = join(workspaceRoot, tree);
        return Effect.gen({ self: this }, function* () {
            const configuration = yield* presets;
            const fs = yield* FileSystem.FileSystem;
            const cliBuildDir = Array.findFirst(words, (word, index) => (word.startsWith('-B') ? Option.liftPredicate(word.length > 2 ? word.slice(2) : (words[index + 1] ?? ''), String.isNonEmpty) : Option.none()));
            const binaryDir = resolve(
                cwd,
                Option.getOrElse(cliBuildDir, () => configuration.binaryDir(preset)),
            );
            const record = configuration.record(binaryDir);
            const basis = yield* configuration.basis(preset);
            yield* Runtime.hold(join(binaryDir, '.cmake', CLIENT, 'build.lock'));
            yield* Effect.forEach(VCPKG_CACHES.flatMap((name) => Array.fromNullishOr(configuration.environmentValue(preset, name))).filter(String.isNonEmpty), (directory) => fs.makeDirectory(resolve(cwd, directory), { recursive: true }), { ...UNBOUNDED, discard: true });
            const stampOf = ({ recorded }: Effect.Success<ReturnType<typeof loadReply>>) => hashArray([basis, ...recorded.flatMap((at) => [at, hashFile(resolve(workspaceRoot, at)) ?? ''])]);
            const compatible = yield* Effect.all([NxWorkspace.decodeFile(RecordFile, record), this.reply(binaryDir)]).pipe(
                Effect.filterOrFail(([held, latest]) => held.basis === basis && latest.failed === undefined),
                Effect.tap(([, { folder, manifest, ninja }]) =>
                    Effect.forEach([join(folder, 'CMakeCache.txt'), join(folder, 'CMakeFiles'), ...Option.toArray(ninja).map(() => join(folder, 'build.ninja')), ...Option.toArray(manifest).map(({ installed }) => resolve(workspaceRoot, installed))], (p) => fs.access(p), { discard: true }),
                ),
                Effect.option,
            );
            const current = compatible.pipe(
                Option.filter(([{ stamp }, latest]) => requested === undefined && stamp === stampOf(latest)),
                Option.map(([, latest]) => latest),
            );
            const writeRecord = Effect.fnUntraced(function* (state: { readonly stamp?: string }) {
                const encoded = yield* encodeRecord({ preset, folder: binaryDir, basis, ...state });
                const directory = dirname(record);
                yield* fs.makeDirectory(directory, { recursive: true });
                const staged = join(yield* fs.makeTempDirectoryScoped({ directory }), basename(record));
                yield* fs.writeFileString(staged, encoded);
                yield* fs.rename(staged, record);
            }, Effect.scoped);
            yield* Option.match(current, {
                onSome: ({ ninja }) =>
                    ninja.pipe(
                        Option.map((program) => run([program, '-C', binaryDir, 'build.ninja'], { cwd })),
                        Effect.transposeOption,
                    ),
                onNone: Effect.fnUntraced(function* () {
                    const queryDir = join(binaryDir, '.cmake/api/v1/query', CLIENT);
                    yield* fs.makeDirectory(queryDir, { recursive: true });
                    yield* Effect.forEach(Struct.keys(Queries), (kind) => fs.writeFileString(join(queryDir, kind), ''), { ...UNBOUNDED, discard: true });
                    yield* run(['cmake', '--preset', preset, ...(Option.isNone(compatible) ? ['--fresh'] : []), ...words], { cwd, stdout: echo(process.stdout), stderr: echo(process.stderr) }).pipe(Effect.onError(() => locate(binaryDir).pipe(Effect.andThen(writeRecord({})), Effect.ignore)));
                }),
            });
            const { index } = yield* locate(binaryDir);
            const configured = yield* current.pipe(
                Option.filter((held) => held.index === index),
                Option.match({
                    onSome: Effect.succeed,
                    onNone: () =>
                        this.reply(binaryDir).pipe(
                            Effect.tap(({ ninja }) =>
                                ninja.pipe(
                                    Option.map((program) => run([program, '-C', binaryDir, '-t', 'cleandead'], { cwd })),
                                    Effect.transposeOption,
                                ),
                            ),
                            Effect.tap((latest) => writeRecord({ stamp: stampOf(latest) })),
                        ),
                }),
            );
            const { folder, projects, targets, tidy, installPrefix } = configured;
            return {
                installPrefix,
                member: (root: string) => {
                    const declared = targets.filter((t) => t.root === root);
                    const own = declared.filter((t) => t.abstract !== true);
                    const languages = new Set(own.flatMap(({ compileGroups = [] }) => compileGroups.map(Struct.get('language'))));
                    const members = Array.dedupe([...own.flatMap((t) => Array.fromNullishOr(t.paths?.build)).map((at) => resolve(folder, at)), ...projects.filter((p) => p.root === root).map(({ directory }) => resolve(workspaceRoot, directory))]);
                    return {
                        buildless: own.length === 0 && projects.some((project) => project.root === root),
                        targets: Result.liftPredicate(Array.dedupe(own.map(Struct.get('name'))), Array.isReadonlyArrayNonEmpty<string>, () => new Cause.NoSuchElementError(`${folder}: configure adds no target of ${root}`)),
                        fixesDirs: Array.dedupe(tidy.filter(({ fixesDir, language }) => fixesDir !== undefined && (languages.size === 0 || languages.has(language))).flatMap(({ fixesDir = '' }) => (isAbsolute(fixesDir) ? [fixesDir] : members.map((dir) => resolve(dir, fixesDir))))),
                    };
                },
                planned: (names: readonly string[]) =>
                    configured.ninja.pipe(
                        Option.map((program) => run([program, '-C', folder, '-f', join(folder, 'build.ninja'), '-n', ...names], { cwd, env: NINJA })),
                        Effect.transposeOption,
                        Effect.map(Option.map(({ stdout }) => CMakeTree.steps(stdout).map(Struct.get('name')))),
                        Effect.catchTag('ExitError', () => Effect.succeedNone),
                    ),
                build: (held: readonly string[], names: Array.NonEmptyReadonlyArray<string>, forwarded: readonly string[], observe?: (output: string) => Effect.Effect<void>) =>
                    run(['cmake', '--build', ...held, '--target', ...names, ...forwarded], { cwd, env: NINJA, stdout: echo(process.stdout, observe), stderr: echo(process.stderr) }),
            };
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const echo = (live: NodeJS.WriteStream, observe: (output: string) => Effect.Effect<void> = () => Effect.void) => {
    const decoder = new TextDecoder();
    return Sink.foldArray(
        () => new Uint8Array(),
        Function.constFalse,
        (_, chunks: Array.NonEmptyReadonlyArray<Uint8Array>) => {
            const bytes = Bytes.concat(chunks);
            live.write(bytes);
            return Effect.as(observe(decoder.decode(bytes, { stream: true })), bytes);
        },
    );
};

// --- [PRESETS]

const byType = Match.discriminator('type');
const sourceFiles = (files: readonly (typeof SourceFile.Type)[], source: (path: string) => string) => Array.dedupe(files.filter(({ isGenerated }) => isGenerated !== true).map(({ path }) => source(path)));
const collectStrings = (value: unknown): readonly string[] =>
    Match.value(value).pipe(
        Match.when(Predicate.isString, (s): readonly string[] => [s]),
        Match.when(
            (v: unknown): v is readonly unknown[] => globalThis.Array.isArray(v),
            (v) => v.flatMap(collectStrings),
        ),
        Match.when(Predicate.isReadonlyObject, (v) => Record.values(v).flatMap(collectStrings)),
        Match.orElse(Array.empty<string>),
    );
const externalEnv = (value: unknown, own: ReadonlySet<string>) => {
    const refs = collectStrings(value).flatMap((text) => [...text.matchAll(ENV_REF)].flatMap(({ groups = {} }) => Array.fromNullishOr(groups['name']).map((name) => ({ name, penv: groups['kind'] === 'penv' }))));
    return Array.dedupe(refs.filter((e) => e.penv || !own.has(e.name)).map(Struct.get('name')));
};
const presetLineage = (byName: ReadonlyMap<string, PresetEntry>, name: string, visited: ReadonlySet<string> = new Set()): readonly PresetEntry[] => {
    const entry = byName.get(name);
    return entry === undefined || visited.has(name) ? [] : [entry, ...Array.ensure(entry.preset.inherits ?? []).flatMap((parent) => presetLineage(byName, parent, new Set(visited).add(name)))];
};
const presetEnvironment = (entries: readonly PresetEntry[]) => Record.fromEntries(entries.toReversed().flatMap(({ preset: { environment = {} } }) => Record.toEntries(environment)));
const allocateName = (name: string, allocated: ReadonlySet<string>): string => (allocated.has(name) ? allocateName(`workflow-${name}`, allocated) : name);
const expandMacros = (text: string, macros: Record.ReadonlyRecord<string, string>, values: Record.ReadonlyRecord<string, string | null> = {}, seen: ReadonlySet<string> = new Set()): string =>
    text.replaceAll(MACRO, (macro, ns: string | undefined, key: string) =>
        Match.value(ns).pipe(
            Match.when('penv', () => process.env[key] ?? ''),
            Match.when('env', () => (seen.has(key) ? '' : Record.get(values, key).pipe(Option.match({ onNone: () => process.env[key] ?? '', onSome: (v) => (v === null ? '' : expandMacros(v, macros, values, new Set(seen).add(key))) })))),
            Match.when(undefined, () => macros[key] ?? macro),
            Match.orElse(() => macro),
        ),
    );

const complement = (platforms: readonly (typeof NxWorkspace.Platform.Type)[]) => NxWorkspace.Platform.literals.filter((each) => !platforms.includes(each));
const flip = (negated: boolean, value: Option.Option<readonly (typeof NxWorkspace.Platform.Type)[]>) => (negated ? Option.map(value, complement) : value);
const enabledPlatforms = (condition: Condition): Option.Option<readonly (typeof NxWorkspace.Platform.Type)[]> =>
    Match.value(condition).pipe(
        byType('equals', 'notEquals', ({ type: op, lhs, rhs }) =>
            flip(
                op === 'notEquals',
                Option.map(
                    Array.findFirst([[lhs, rhs] as const, [rhs, lhs] as const], ([m, n]) => (m === HOST_SYSTEM ? NxWorkspace.platform(n) : Option.none())),
                    Array.of,
                ),
            ),
        ),
        byType('inList', 'notInList', ({ type: op, string, list }) => flip(op === 'notInList', string === HOST_SYSTEM ? Option.some(Array.dedupe(Array.filterMap(list, (n) => Result.fromOption(NxWorkspace.platform(n), Function.constVoid)))) : Option.none())),
        byType('allOf', ({ conditions }) => {
            const sets = Array.filterMap(conditions, (c) => Result.fromOption(enabledPlatforms(c), Function.constVoid));
            return Array.match(sets, { onEmpty: Option.none, onNonEmpty: (all) => Option.some(all.reduce((l, r) => Array.intersection(l, r))) });
        }),
        byType('anyOf', ({ conditions }) => Option.map(Option.all(conditions.map(enabledPlatforms)), (sets) => Array.dedupe(sets.flat()))),
        byType('not', ({ condition: inner }) => Option.map(enabledPlatforms(inner), complement)),
        Match.orElse(() => Option.none<readonly (typeof NxWorkspace.Platform.Type)[]>()),
    );
const evaluateCondition = (condition: Condition, expand: (text: string) => string): boolean =>
    Match.value(condition).pipe(
        byType('const', ({ value }) => value),
        byType('equals', 'notEquals', ({ type: op, lhs, rhs }) => (expand(lhs) === expand(rhs)) !== (op === 'notEquals')),
        byType('inList', 'notInList', ({ type: op, string, list }) => list.map(expand).includes(expand(string)) !== (op === 'notInList')),
        byType(
            'matches',
            'notMatches',
            ({ type: op, string, regex }) =>
                Result.getOrElse(
                    Result.try(() => new RegExp(expand(regex), 'u').test(expand(string))),
                    Function.constFalse,
                ) !==
                (op === 'notMatches'),
        ),
        byType('anyOf', ({ conditions }) => conditions.some((c) => evaluateCondition(c, expand))),
        byType('allOf', ({ conditions }) => conditions.every((c) => evaluateCondition(c, expand))),
        byType('not', ({ condition: inner }) => !evaluateCondition(inner, expand)),
        Match.exhaustive,
    );

// --- [VCPKG]

const traceIncludes = Effect.fnUntraced(function* (seeds: readonly string[]) {
    const fs = yield* FileSystem.FileSystem;
    const walk = (file: string, seen: ReadonlySet<string>): Effect.Effect<readonly string[], PlatformError.PlatformError> =>
        seen.has(file)
            ? Effect.succeed([])
            : Effect.gen(function* () {
                  const content = yield* fs.readFileString(file).pipe(
                      Effect.asSome,
                      Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
                  );
                  const dir = dirname(file);
                  const stripped = Option.getOrElse(content, () => '').replaceAll(/#\[(?<eq>=*)\[[\s\S]*?\]\k<eq>\]|#[^\n\r]*/gv, '');
                  const refs = Array.dedupe([...stripped.matchAll(/\binclude\s*\(\s*(?:"(?<q>[^"]+)"|(?<b>[^\s"\(\)]+))/giv)].flatMap(({ groups }) => Array.fromNullishOr(groups?.['q'] ?? groups?.['b'])).map((t) => resolve(dir, t.replaceAll('${CMAKE_CURRENT_LIST_DIR}', dir))));
                  const existing = Option.isNone(content) ? [] : yield* Effect.filter(refs, (c) => fs.exists(c), UNBOUNDED);
                  const nextSeen = new Set(seen).add(file);
                  const nested = yield* Effect.forEach(existing, (next) => walk(next, nextSeen), UNBOUNDED);
                  return Option.isNone(content) ? [] : [file, ...nested.flat()];
              });
    return Array.dedupe((yield* Effect.forEach(seeds, (seed) => walk(seed, new Set()), UNBOUNDED)).flat());
});

const overlayTriplets = Effect.fnUntraced(function* (directories: readonly string[], names: readonly string[]) {
    const fs = yield* FileSystem.FileSystem;
    const found = yield* Effect.forEach(
        names,
        (name) =>
            Effect.findFirst(
                directories.map((directory) => join(directory, `${name}.cmake`)),
                (file) => fs.exists(file),
            ),
        UNBOUNDED,
    );
    return yield* traceIncludes(Array.getSomes(found));
});

const vcpkgLayout = Effect.fnUntraced(function* (manifest: string, cwd: string, variable: (name: string) => Option.Option<string>, environment: (name: string) => string | undefined) {
    const manifests = Array.getSomes(
        yield* Effect.forEach(
            ['vcpkg.json', 'vcpkg-configuration.json'],
            (name) => {
                const file = join(manifest, name);
                return NxWorkspace.decodeOptionalFile(Registries, file).pipe(Effect.map(Option.map((document) => ({ file, document }))));
            },
            UNBOUNDED,
        ),
    );
    const declared = manifests.flatMap(({ document }) => [document.configuration, document['vcpkg-configuration'], document]).filter(Predicate.isNotUndefined);
    const options = Option.toArray(variable('VCPKG_INSTALL_OPTIONS')).flatMap(String.split(';'));
    const overlay = Record.map(OVERLAYS, (name, key) => {
        const flag = `--${key}=`;
        const cli = [...Option.toArray(variable(name)).flatMap(String.split(';')), ...options.filter(String.startsWith(flag)).map((arg) => arg.slice(flag.length))];
        const paths = (entries: readonly string[]) => entries.filter(String.isNonEmpty).map((at) => resolve(cwd, at));
        return Array.dedupe([...paths(cli), ...declared.flatMap((held) => (held[key] ?? []).map((at) => resolve(manifest, at))), ...paths((environment(name) ?? '').split(delimiter))]);
    });
    return { manifests, overlay };
});

const overlayPort = (directories: readonly string[], name: string) => {
    const port = Effect.fnUntraced(function* (root: string) {
        const manifest = join(root, 'vcpkg.json');
        const document = yield* NxWorkspace.decodeOptionalFile(Port, manifest);
        const control = join(root, 'CONTROL');
        return Option.isSome(document) ? Option.some({ root, manifest, name: document.value.name }) : Option.map(yield* NxWorkspace.read(control), (text) => ({ root, manifest: control, name: /^source:[\t ]*(?<name>\S+)/imv.exec(text)?.groups?.['name'] }));
    });
    return Effect.findFirstFilter(
        directories,
        Effect.fnUntraced(function* (directory) {
            const candidate = yield* port(directory);
            const selected = Option.isSome(candidate) ? candidate : yield* port(join(directory, name));
            return Option.isSome(selected) && selected.value.name === name ? Result.succeed(selected.value) : Result.fail(directory);
        }),
    );
};

const readVcpkg = Effect.fnUntraced(function* (
    stated: { readonly manifest: string; readonly installed: string; readonly triplet: string },
    hostTriplet: Option.Option<string>,
    cwd: string,
    source: (at: string) => string,
    variable: (name: string) => Option.Option<string>,
    environment: (key: string) => string | undefined,
) {
    const { manifest, installed, triplet } = stated;
    const { overlay } = yield* vcpkgLayout(manifest, cwd, variable, environment);
    const active = Array.dedupe([triplet, ...Option.toArray(hostTriplet)]);
    const hasPorts = Array.isReadonlyArrayNonEmpty(overlay['overlay-ports']);
    const updateNames = hasPorts ? (yield* NxWorkspace.list(join(installed, 'vcpkg', 'updates'))).filter((n) => /^\d+$/v.test(n)).toSorted() : [];
    const statusFiles = [join(installed, 'vcpkg', 'status'), ...updateNames.map((n) => join(installed, 'vcpkg', 'updates', n))];
    const [tracedTriplets, statusDocs] = yield* Effect.all([overlayTriplets(overlay['overlay-triplets'], active), hasPorts ? Effect.map(Effect.forEach(statusFiles, NxWorkspace.read, UNBOUNDED), Array.getSomes) : Effect.succeed(Array.empty<string>())], UNBOUNDED);
    const installedSpecs = Record.values(
        Record.fromEntries(
            statusDocs.flatMap((text) =>
                text.split(/\r?\n\r?\n+/v).flatMap((stanza) => {
                    const fields = Record.fromEntries(
                        [...stanza.matchAll(/^(?<key>Architecture|Feature|Package|Status|Version):(?:\s*(?<value>\S.*)|(?![\s\S]*\S)\s*(?<value>[\s--[\n\r\u{2028}\u{2029}]]))$/gmv)].flatMap(({ groups }) =>
                            groups?.['key'] !== undefined && groups['value'] !== undefined ? [[groups['key'], groups['value'].trim()] as const] : [],
                        ),
                    );
                    const { Package: name, Version: version, Architecture: archTriplet, Status: status } = fields;
                    return 'Feature' in fields || name === undefined || version === undefined || archTriplet === undefined || status === undefined ? [] : [[`${name}:${archTriplet}`, { name, version, triplet: archTriplet, installed: status.split(/\s+/v).at(-1) === 'installed' }] as const];
                }),
            ),
        ),
    ).filter((s) => s.installed && active.includes(s.triplet));
    const owned = Array.getSomes(
        yield* Effect.forEach(
            installedSpecs,
            Effect.fnUntraced(function* (s) {
                const found = yield* overlayPort(overlay['overlay-ports'], s.name);
                return yield* found.pipe(
                    Option.map((port) =>
                        Effect.map(NxWorkspace.read(join(installed, 'vcpkg', 'info', `${s.name}_${s.version}_${s.triplet}.list`)), (c) => ({
                            ...s,
                            root: port.root,
                            manifest: port.manifest,
                            owns: Option.match(c, { onNone: Array.empty<string>, onSome: (t) => t.split(/\r?\n/v).filter((l) => String.isNonEmpty(l) && !l.endsWith('/')) }),
                        })),
                    ),
                    Effect.transposeOption,
                );
            }),
            UNBOUNDED,
        ),
    );
    return {
        tripletRoots: overlay['overlay-triplets'].map(source),
        triplets: tracedTriplets.map(source),
        ports: Record.values(Array.groupBy(owned, Struct.get('root'))).map((g) => ({ name: g[0].name, root: source(g[0].root), manifest: source(g[0].manifest), directory: source(installed), artifacts: Array.dedupe(g.flatMap(Struct.get('owns'))).map((e) => source(join(installed, e))) })),
    };
});

// --- [FILE_API]

const locate = Effect.fnUntraced(
    function* (folder: string) {
        const reply = join(folder, '.cmake/api/v1/reply');
        const names = (yield* FileSystem.FileSystem.use((fs) => fs.readDirectory(reply))).toSorted();
        const newest = (kind: string) => names.findLast(String.startsWith(`${kind}-`))?.slice(kind.length);
        const stamp = yield* Effect.fromNullishOr(newest('index'));
        const error = newest('error') ?? stamp;
        return { folder, reply, index: `index${stamp}`, ...(error > stamp && { failed: join(reply, `error${error}`) }) };
    },
    Effect.catchReason('PlatformError', 'NotFound', (_, cause) => new Cause.NoSuchElementError(cause.message)),
);

const readPresets = Effect.fnUntraced(function* (workspaceRoot: string, tree: string, records: string) {
    const sourceDir = join(workspaceRoot, tree);
    const hostSystemName = type().replace(/^Windows_NT$/v, 'Windows');
    const baseMacros = (fileDir: string): Record.ReadonlyRecord<string, string> => ({ sourceDir, sourceParentDir: dirname(sourceDir), sourceDirName: basename(sourceDir), fileDir, hostSystemName, pathListSep: delimiter, dollar: '$' });
    const follow = (file: string, stack: ReadonlySet<string> = new Set()): Effect.Effect<readonly (readonly [string, typeof Presets.Type])[], PlatformError.PlatformError | NxError, FileSystem.FileSystem> =>
        stack.has(file)
            ? Effect.fail(NxError.of({ _tag: 'Refused', detail: 'Cyclic include among presets files', findings: [file, ...stack] }, file))
            : Effect.gen(function* () {
                  const doc = yield* NxWorkspace.decodeFile(Presets, file, { root: workspaceRoot });
                  const folder = join(workspaceRoot, posix.dirname(file));
                  const next = new Set(stack).add(file);
                  const macros = baseMacros(folder);
                  const nested = yield* Effect.forEach(doc.include ?? [], (at) => follow(NxWorkspace.relativize(workspaceRoot, resolve(folder, expandMacros(at, macros))), next), UNBOUNDED);
                  return [[file, doc] as const, ...nested.flat()];
              });
    const user = posix.join(tree, 'CMakeUserPresets.json');
    const project = yield* follow(posix.join(tree, 'CMakePresets.json'));
    const read = Record.fromEntries([...project, ...(yield* follow(user).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed([]))))]);
    const indexKind = (kind: Step) => new Map(Record.toEntries(read).flatMap(([file, doc]) => (doc[`${kind}Presets`] ?? []).map((preset) => [preset.name, { preset, fileDir: join(workspaceRoot, posix.dirname(file)), version: doc.version ?? 1 }] as const)));
    const kinds = { configure: indexKind('configure'), build: indexKind('build'), test: indexKind('test'), package: indexKind('package') };
    const stated = <K extends 'binaryDir' | 'generator' | 'configurePreset' | 'inheritConfigureEnvironment' | 'jobs' | 'toolchainFile'>(kind: Step, name: string, key: K) => Array.findFirst(presetLineage(kinds[kind], name), (entry) => Option.map(Option.fromUndefinedOr(entry.preset[key]), (value) => ({ entry, value })));
    const effectiveCondition = (kind: Step, name: string) => (kinds[kind].get(name)?.preset.condition === null ? Option.none() : Array.findFirst(presetLineage(kinds[kind], name), (entry) => Option.map(Option.fromNullishOr(entry.preset.condition), (condition) => ({ entry, condition }))));
    const mergedEnv = (kind: Step, name: string, configureOverride?: string): Record.ReadonlyRecord<string, string | null> => {
        const [self, ...inherited] = presetLineage(kinds[kind], name);
        const configureName = kind === 'configure' ? undefined : (configureOverride ?? stated(kind, name, 'configurePreset').pipe(Option.map(Struct.get('value')), Option.getOrUndefined));
        const inheritConfigure = kind !== 'configure' && configureName !== undefined && !Option.exists(stated(kind, name, 'inheritConfigureEnvironment'), ({ value }) => !value);
        return { ...presetEnvironment(inherited), ...(inheritConfigure && presetEnvironment(presetLineage(kinds.configure, configureName))), ...self?.preset.environment };
    };
    const expandFor = (kind: Step, name: string, origin: PresetEntry) => {
        const configureName =
            kind === 'configure'
                ? name
                : stated(kind, name, 'configurePreset').pipe(
                      Option.map(Struct.get('value')),
                      Option.getOrElse(() => ''),
                  );
        const generator = stated('configure', configureName, 'generator').pipe(
            Option.map(Struct.get('value')),
            Option.getOrElse(() => ''),
        );
        const macros: Record.ReadonlyRecord<string, string> = { ...baseMacros(origin.version >= 12 ? origin.fileDir : (kinds[kind].get(name)?.fileDir ?? origin.fileDir)), presetName: name, configurePresetName: configureName, generator };
        const values = mergedEnv(kind, name);
        return (text: string) => expandMacros(text, macros, values);
    };
    const cacheVariable = (name: string, key: string) =>
        Array.findFirst(presetLineage(kinds.configure, name), (entry) => Option.map(Option.fromUndefinedOr(entry.preset.cacheVariables?.[key]), (value) => ({ entry, value }))).pipe(
            Option.flatMap(({ entry, value }) =>
                Option.fromNullishOr(value).pipe(
                    Option.map((held) => (Predicate.isObject(held) ? held.value : held)),
                    Option.map((held) => (Predicate.isBoolean(held) ? `${held}`.toUpperCase() : expandFor('configure', name, entry)(held))),
                ),
            ),
        );
    const configuredEnvironment = (name: string, key: string) =>
        Option.match(Option.all([Option.fromUndefinedOr(kinds.configure.get(name)), Option.fromUndefinedOr(mergedEnv('configure', name)[key])]), { onNone: () => process.env[key], onSome: ([origin, value]) => (value === null ? undefined : expandFor('configure', name, origin)(value)) });
    const toolchain = (name: string) => [
        Option.map(stated('configure', name, 'toolchainFile'), ({ entry, value }) => expandFor('configure', name, entry)(value)).pipe(
            Option.orElse(() => cacheVariable(name, 'CMAKE_TOOLCHAIN_FILE')),
            Option.getOrUndefined,
        ),
        Option.getOrUndefined(cacheVariable(name, 'VCPKG_CHAINLOAD_TOOLCHAIN_FILE')),
        Option.getOrUndefined(cacheVariable(name, 'CMAKE_SYSTEM_NAME')),
    ];
    const ports = Effect.fnUntraced(function* (name: string) {
        const variable = (key: string) => cacheVariable(name, key);
        const directory = Option.getOrElse(variable('VCPKG_MANIFEST_DIR'), () => sourceDir);
        const { manifests, overlay } = yield* vcpkgLayout(resolve(sourceDir, directory), sourceDir, variable, (key) => configuredEnvironment(name, key));
        const features = Option.toArray(variable('VCPKG_MANIFEST_FEATURES')).flatMap(String.split(';'));
        const defaults = !Option.exists(variable('VCPKG_MANIFEST_NO_DEFAULT_FEATURES'), (held) => /^(?:1|on|true|y|yes)$/iv.test(held));
        const dependencies = Array.dedupe(
            manifests
                .flatMap(({ document }) => [...(document.dependencies ?? []), ...[...features, ...(defaults ? (document['default-features'] ?? []) : [])].flatMap((feature) => document.features?.[feature]?.dependencies ?? [])])
                .map((dependency) => (typeof dependency === 'string' ? { name: dependency } : dependency))
                .filter(
                    ({ platform: hosts }: { readonly platform?: string }) =>
                        hosts === undefined ||
                        hosts.split(/[,\|]/v).some((terms) =>
                            terms.split('&').every((term) => {
                                const system = term.replace('!', '').trim();
                                return [NxWorkspace.platform(system), NxWorkspace.architecture(system)].some((held) => Option.exists(held, (host) => host === platform || host === arch)) !== term.includes('!');
                            }),
                        ),
                )
                .map(Struct.get('name')),
        );
        const held = yield* Effect.forEach(
            dependencies,
            (port) =>
                Effect.map(
                    overlayPort(overlay['overlay-ports'], port),
                    Option.map(({ root, manifest }) => ({ name: port, root: NxWorkspace.relativize(workspaceRoot, root), manifest: NxWorkspace.relativize(workspaceRoot, manifest) })),
                ),
            UNBOUNDED,
        );
        const files = yield* Effect.all(
            [
                traceIncludes(toolchain(name).filter(Predicate.isNotUndefined).filter(isAbsolute)),
                overlayTriplets(
                    overlay['overlay-triplets'],
                    ['VCPKG_TARGET_TRIPLET', 'VCPKG_HOST_TRIPLET'].flatMap((key) => Option.toArray(variable(key))),
                ),
            ],
            UNBOUNDED,
        );
        return { sources: [...manifests.map(Struct.get('file')), ...files.flat()].map((file) => NxWorkspace.relativize(workspaceRoot, file)), members: Array.getSomes(held).filter(({ root }) => NxWorkspace.isWorkspacePath(root)) };
    });
    const visibleEntries = (kind: Step, configures?: ReadonlySet<string>) =>
        new Map(
            [...kinds[kind].entries()].filter(
                ([
                    name,
                    {
                        preset: { hidden },
                    },
                ]) =>
                    hidden !== true &&
                    (configures === undefined || Option.exists(stated(kind, name, 'configurePreset'), ({ value }) => configures.has(value))) &&
                    Option.match(effectiveCondition(kind, name), { onNone: Function.constTrue, onSome: ({ entry, condition }) => !collectStrings(condition).some((s) => s.includes('$vendor{')) && evaluateCondition(condition, expandFor(kind, name, entry)) }),
            ),
        );
    const visibleConfigure = visibleEntries('configure');
    const configureSet = new Set(visibleConfigure.keys());
    const visible: Record.ReadonlyRecord<Step, ReadonlyMap<string, PresetEntry>> = { configure: visibleConfigure, build: visibleEntries('build', configureSet), test: visibleEntries('test', configureSet), package: visibleEntries('package', configureSet) };
    const configures = [...configureSet];
    const declared = new Set(kinds.configure.keys());
    const stepFor = (kind: Exclude<Step, 'configure'>, configure: string) => [...visible[kind].keys()].find((name) => Option.exists(stated(kind, name, 'configurePreset'), ({ value }) => value === configure));
    const plainPlan = (configure: string) => ({ name: configure, configure, build: stepFor('build', configure), test: stepFor('test', configure), package: stepFor('package', configure) });
    const workflows = Record.values(read)
        .flatMap(({ workflowPresets = [] }) => workflowPresets)
        .filter(({ steps }) => steps[0].type === 'configure' && steps.every(({ type: kind, name }) => visible[kind].has(name)))
        .map(({ name, steps }) => {
            const plain = plainPlan(steps[0].name);
            const pick = (kind: Exclude<Step, 'configure'>) => steps.find((each) => each.type === kind)?.name ?? plain[kind];
            return { ...plain, name, build: pick('build'), test: pick('test'), package: pick('package') };
        });
    const [, aliases] = Array.mapAccum(
        workflows.filter(({ name, configure }) => name !== configure),
        declared.union(new Set(workflows.map(Struct.get('name')))),
        (allocated, w) => {
            const name = declared.has(w.name) ? allocateName(w.name, allocated) : w.name;
            return [allocated.union(new Set([name])), { ...w, name }] as const;
        },
    );
    return {
        read,
        user,
        tracked: project.map(([file]) => file),
        declared,
        configures,
        planned: [...configures.map((configure) => workflows.find((w) => w.name === configure && w.configure === configure) ?? plainPlan(configure)), ...aliases],
        lineage: (name: string) => Array.dedupe(presetLineage(kinds.configure, name).map(({ preset }) => preset.name)),
        platforms: (name: string) => effectiveCondition('configure', name).pipe(Option.flatMap(({ condition }) => enabledPlatforms(condition))),
        binaryDir: (name: string) => Option.match(stated('configure', name, 'binaryDir'), { onNone: () => sourceDir, onSome: ({ entry, value }) => resolve(sourceDir, expandFor('configure', name, entry)(value)) }),
        ports,
        toolchain,
        environmentValue: configuredEnvironment,
        tidy: (name: string) => TIDY_VARIABLES.some((key) => Option.exists(cacheVariable(name, key), String.isNonEmpty)),
        sanitized: (name: string) => Option.exists(cacheVariable(name, 'TOOLCHAIN_SANITIZERS'), String.isNonEmpty),
        basis: Effect.fnUntraced(function* (name: string) {
            const files = yield* traceIncludes(toolchain(name).filter(Predicate.isNotUndefined).filter(isAbsolute));
            const entries = presetLineage(kinds.configure, name);
            const variables = [
                ...externalEnv(entries.map(Struct.get('preset')), new Set()),
                ...Record.values(OVERLAYS),
                ...CMakeTree.identity,
                'CC',
                'CXX',
                'CMAKE_C_COMPILER_LAUNCHER',
                'CMAKE_CXX_COMPILER_LAUNCHER',
                'CMAKE_OBJC_COMPILER_LAUNCHER',
                'CMAKE_OBJCXX_COMPILER_LAUNCHER',
                'SDKROOT',
                'DEVELOPER_DIR',
                'TOOLCHAINS',
            ];
            return hashObject({ entries, variables: Array.dedupe(variables).map((variable) => [variable, process.env[variable]]), files: files.map((at) => [at, hashFile(at)]) });
        }),
        buildJobs: (name: string) => stated('build', name, 'jobs').pipe(Option.map(Struct.get('value')), Option.getOrUndefined),
        testJobs: (name: string) => Array.findFirst(presetLineage(kinds.test, name), ({ preset }) => Option.fromUndefinedOr(preset.execution?.jobs)).pipe(Option.getOrUndefined),
        testEnvironment: (test: string, configure: string) => {
            const effective = mergedEnv('test', test, configure);
            return externalEnv(Record.values(effective).filter(Predicate.isString), new Set(Record.keys(Record.filter(effective, Predicate.isString))));
        },
        record: (folder: string) => join(records, `${hashArray([folder])}.json`),
        environment: Array.dedupe([...externalEnv(read, new Set()), ...Record.values(OVERLAYS)]),
    };
});

const loadReply = Effect.fnUntraced(function* (workspaceRoot: string, cwd: string, located: Effect.Success<ReturnType<typeof locate>>) {
    const fs = yield* FileSystem.FileSystem;
    const read = <S extends Schema.Top>(schema: S, { jsonFile }: { readonly jsonFile: string }) => NxWorkspace.decodeFile(schema, join(located.reply, jsonFile));
    const kinds = yield* Effect.flatMap(read(Index, { jsonFile: located.index }), ({ reply }) => Effect.fromNullishOr(reply[CLIENT]));
    const readQuery = <K extends keyof typeof Queries>(kind: K) => read(Queries[kind], kinds[kind]);
    const [{ paths, configurations }, files, { toolchains }, { entries }] = yield* Effect.all([readQuery('codemodel-v2'), readQuery('cmakeFiles-v1'), readQuery('toolchains-v1'), readQuery('cache-v2')], UNBOUNDED);
    yield* resolve(paths.source) === cwd && resolve(paths.build) === located.folder ? Effect.void : Effect.fail(new Cause.NoSuchElementError(`CMake File API reply at ${located.reply} belongs to ${paths.source} and ${paths.build}`));
    const source = (at: string) => NxWorkspace.relativize(workspaceRoot, resolve(paths.source, at));
    const built = (at: string) => NxWorkspace.relativize(workspaceRoot, resolve(paths.build, at));
    const variable = (name: string) => Option.fromUndefinedOr(entries.find((e) => e.name === name && e.value.length > 0)?.value);
    const stated = Option.all({ manifest: variable('VCPKG_MANIFEST_DIR'), installed: variable('VCPKG_INSTALLED_DIR'), triplet: variable('VCPKG_TARGET_TRIPLET') });
    const manifest = Option.map(stated, ({ manifest: root, installed }) => ({ manifest: source(join(root, 'vcpkg.json')), configuration: join(root, 'vcpkg-configuration.json'), status: join(installed, 'vcpkg', 'status'), installed: source(installed) }));
    const recorded = Array.dedupe(files.inputs.filter(({ isGenerated, isCMake }) => isGenerated !== true && isCMake !== true).map(({ path }) => source(path))).filter((at) => !Option.exists(manifest, ({ installed }) => NxWorkspace.ancestors(at).includes(installed)));
    const globbed = (files.globsDependent ?? []).map((dep) => ({ glob: source(dep.recurse === true ? join(dirname(dep.expression), '**', basename(dep.expression)) : dep.expression), matched: dep.paths.map((p) => source(join(...Array.fromNullishOr(dep.relative), p))) }));
    const directories = configurations[0].directories.map((dir) => ({ root: source(dir.source), directory: built(dir.build), install: dir.hasInstallRule === true }));
    const projects = configurations[0].projects.flatMap(({ name, directoryIndexes }) => {
        const owned = directoryIndexes.flatMap((at) => Array.fromNullishOr(directories[at]));
        return Array.take(owned, 1).map((top) => ({ ...top, name, directories: owned }));
    });
    const allTargets = configurations.flatMap((c) => [...c.targets, ...(c.abstractTargets ?? [])]);
    const targets = yield* Effect.forEach(
        allTargets,
        (listed) =>
            Effect.zipWith(read(Target, listed), Effect.fromNullishOr(projects[listed.projectIndex]), (target, { root }) => {
                const sources = target.sources ?? [];
                const interfaceSources = target.interfaceSources ?? [];
                const fileSets = target.fileSets ?? [];
                const exposed = fileSets.map(({ visibility }) => visibility !== 'PRIVATE');
                const generatedSets = fileSets.map((set) => (set.name === 'generated_artifacts' ? (set.sources ?? []) : undefined));
                const generated = [...generatedSets.flatMap((generatedFiles) => generatedFiles ?? []), ...sources.filter(({ fileSetIndexes = [] }) => fileSetIndexes.some((i) => generatedSets[i] !== undefined))];
                const linkPaths = (target.link?.commandFragments ?? [])
                    .filter(({ role }) => role === 'flags' || role === 'libraries')
                    .map(({ fragment }) => fragment.replace(/^"(?<path>.+)"$/v, '$<path>'))
                    .filter(isAbsolute);
                const { nodes, files: graphFiles } = target.backtraceGraph;
                return {
                    ...target,
                    root,
                    files: sourceFiles([...sources, ...interfaceSources, ...fileSets.flatMap((s) => s.sources ?? [])], source),
                    interfaceFiles: sourceFiles([...interfaceSources, ...sources.filter(({ fileSetIndexes = [] }) => fileSetIndexes.some((i) => exposed[i] === true)), ...fileSets.flatMap((s, i) => (exposed[i] === true ? (s.sources ?? []) : []))], source),
                    generatedArtifacts: Array.dedupe(generated.filter(({ isGenerated }) => isGenerated === true).map(({ path }) => source(path))).filter(NxWorkspace.isContained),
                    linkFiles: linkPaths.map(source),
                    appRuntime: linkPaths.some((path) => APP_RUNTIME.test(path)),
                    includePaths: (target.compileGroups ?? []).flatMap(({ includes = [] }) => includes.map(({ path }) => source(path))),
                    interfacePaths: (target.interfaceIncludes ?? []).map(({ path }) => source(path)),
                    calledFrom: (at: number | undefined) =>
                        Array.unfold(at, (i) => Option.map(Option.fromUndefinedOr(nodes[i ?? -1]), ({ file, parent }) => [file, parent] as const))
                            .slice(-1)
                            .flatMap((f) => Array.fromNullishOr(graphFiles[f]).map(source)),
                };
            }),
        UNBOUNDED,
    );
    const defined = targets.filter((t) => t.imported !== true && t.backtraceGraph.nodes[t.backtrace ?? -1]?.command !== undefined);
    const imported = targets.filter((t) => t.imported === true);
    const byId = new Map([...defined, ...imported].map((t) => [t.id, t] as const));
    return {
        ...located,
        buildType: Option.getOrUndefined(variable('CMAKE_BUILD_TYPE')),
        ninja: Option.filter(variable('CMAKE_GENERATOR'), String.startsWith('Ninja')).pipe(Option.flatMap(() => variable('CMAKE_MAKE_PROGRAM'))),
        compileJobs: Option.gen(function* () {
            const pool = yield* variable('CMAKE_JOB_POOL_COMPILE');
            const pools = yield* variable('CMAKE_JOB_POOLS');
            const entry = yield* Array.findFirst(pools.split(';'), String.startsWith(`${pool}=`));
            return Number(entry.slice(pool.length + 1));
        }).pipe(Option.getOrUndefined),
        installPrefix: variable('CMAKE_INSTALL_PREFIX'),
        source,
        built,
        projects,
        recorded,
        globbed,
        targets: defined,
        imported,
        byId,
        staleInputs: Effect.fnUntraced(function* <E>(list: (globs: readonly string[]) => Effect.Effect<readonly (readonly string[])[], E>) {
            const configured = yield* fs.stat(join(located.reply, located.index));
            const inputs = new Set(recorded);
            const listed = globbed.filter(({ glob }) => NxWorkspace.isContained(glob));
            const [held, found] = yield* Effect.all(
                [
                    Effect.forEach(
                        Array.dedupe([...recorded, ...globbed.flatMap(Struct.get('matched'))]),
                        (at) =>
                            fs.stat(join(workspaceRoot, at)).pipe(
                                Effect.map(({ mtime }) => (inputs.has(at) && Option.exists(mtime, (e) => Option.exists(configured.mtime, (w) => Order.isGreaterThan(Order.Date)(e, w))) ? [{ change: 'changed', at } as const] : [])),
                                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed([{ change: 'vanished', at } as const])),
                            ),
                        UNBOUNDED,
                    ),
                    list(listed.map(Struct.get('glob'))),
                ],
                UNBOUNDED,
            );
            const added = Array.zipWith(listed, found, ({ matched }, current) => Array.difference(current, matched)).flat();
            return [...held.flat(), ...added.map((at) => ({ change: 'added', at }) as const)];
        }),
        executables: (hostPackages: Record.ReadonlyRecord<string, string> = {}, hostLinks: Record.ReadonlyRecord<string, string> = {}) => {
            const linked = [...byId.values()];
            const edges = linked.flatMap((t) => [...(t.dependencies ?? []), ...(t.linkLibraries ?? []), ...(t.interfaceLinkLibraries ?? [])].flatMap(({ id = '' }) => Array.fromNullishOr(byId.get(id))).map((d) => [t, d] as const));
            const graph = Reach(linked, edges);
            const reachable = (seeds: Predicate.Predicate<(typeof linked)[number]>) => new Set(graph.reach(linked.filter(seeds), 'incoming'));
            const linkPatterns = Record.toEntries(hostLinks).map(([p, host]) => ({ host, regex: new RegExp(p, 'u') }));
            const hosts = Array.dedupe([...Record.values(hostPackages), ...Record.values(hostLinks), 'metal']).map((host) => {
                const patterns = linkPatterns.filter((e) => e.host === host).map(Struct.get('regex'));
                return {
                    host,
                    reached: reachable(
                        (t) => Option.exists(String.indexOf('::')(t.name), (end) => hostPackages[t.name.slice(0, end)] === host) || (host === 'metal' && t.files.some((at) => posix.extname(at) === '.metal')) || patterns.some((r) => r.test((t.link?.commandFragments ?? []).map(Struct.get('fragment')).join(' '))),
                    ),
                };
            });
            const benchmarked = reachable((t) => t.imported === true && BENCHMARK_TARGETS.has(t.name));
            const execs = defined.filter((t) => t.type === 'EXECUTABLE' && t.abstract !== true).map((t) => ({ root: t.root, artifacts: t.artifacts ?? [], benchmark: benchmarked.has(t), host: Array.findFirst(hosts, ({ reached }) => reached.has(t)).pipe(Option.map(Struct.get('host')), Option.getOrUndefined) }));
            return Array.groupBy(execs, Struct.get('root'));
        },
        tidy: toolchains.flatMap(({ language }) =>
            Option.toArray(variable(`CMAKE_${language}_CLANG_TIDY`)).map((launcher) => {
                const rawConfig = parseArgs({ args: launcher.replaceAll(/(?<=^|;)-(?!-)/gv, '--').split(';'), options: { 'config-file': { type: 'string' } }, strict: false, allowPositionals: true }).values['config-file'];
                return { language, launcher, config: Option.map(Option.liftPredicate(rawConfig, Predicate.isString), (at) => NxWorkspace.relativize(workspaceRoot, resolve(located.folder, at))), fixesDir: Option.getOrUndefined(variable(`CMAKE_${language}_CLANG_TIDY_EXPORT_FIXES_DIR`)) };
            }),
        ),
        cachePatterns: [
            ...Option.toArray(stated).map(Struct.get('installed')),
            ...Option.toArray(variable('VCPKG_INSTALL_OPTIONS'))
                .flatMap(String.split(';'))
                .flatMap((f) => Array.fromNullishOr(/^--x-(?:buildtrees|packages)-root=(?<dir>.+)$/v.exec(f)?.groups?.['dir'])),
            ...Option.toArray(variable('TOOLCHAIN_LTO_CACHE_DIR')),
        ]
            .map(source)
            .filter(NxWorkspace.isContained),
        manifest,
        tested: Effect.map(
            Effect.forEach(
                directories.map(Struct.get('directory')),
                (dir) => NxWorkspace.read(join(workspaceRoot, dir, 'CTestTestfile.cmake')).pipe(Effect.map(Option.filter((text) => new CMakeLists({ text, file: join(workspaceRoot, dir, 'CTestTestfile.cmake') }).calls('add_test', 'include'))), Effect.map(Option.map((text) => [dir, APP_RUNTIME.test(text)] as const))),
                UNBOUNDED,
            ),
            (found) => new Map(Array.getSomes(found)),
        ),
        vcpkg: (environment: (key: string) => string | undefined) => Option.map(stated, (v) => readVcpkg(v, variable('VCPKG_HOST_TRIPLET'), cwd, source, variable, environment)).pipe(Effect.transposeOption),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { CMakeTree };
