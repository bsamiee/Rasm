import { type } from 'node:os';
import { basename, delimiter, dirname, isAbsolute, join, posix, resolve } from 'node:path';
import process from 'node:process';
import { parseArgs } from 'node:util';
import { hashArray, type ProjectGraphProjectNode } from '@nx/devkit';
import { hashFile, hashObject } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { Reach } from '@rasm/nx/reach';
import { Runtime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Bytes, Cause, Data, Effect, FileSystem, Function, identity, Match, Option, type PlatformError, Predicate, Record, Result, Schema, SchemaTransformation, Sink, String, Struct } from 'effect';
import { CMakeLists } from '#/cmake-lists';

// --- [VALUES] --------------------------------------------------------------------------

const CLIENT = `client-${basename(NxWorkspace.readPackageManifest(import.meta.url).name)}`;
const UNBOUNDED = { concurrency: 'unbounded' } as const;
const STEPS = ['configure', 'build', 'test', 'package'] as const;
const MACRO = /\$(?<ns>p?env|vendor)?\{(?<name>[^\}]+)\}/gv;
const ENV_REF = /\$(?<kind>p?env)\{(?<name>\w+)\}/gv;
const OVERLAYS = { 'overlay-ports': 'VCPKG_OVERLAY_PORTS', 'overlay-triplets': 'VCPKG_OVERLAY_TRIPLETS' } as const;
const HOST_SYSTEM = '${hostSystemName}';
const VCPKG_CACHES = ['VCPKG_DEFAULT_BINARY_CACHE', 'VCPKG_DOWNLOADS', 'X_VCPKG_REGISTRIES_CACHE'] as const;
const LANGUAGES = ['C', 'CXX', 'OBJC', 'OBJCXX'] as const;
const OUTPUTS = ['ARCHIVE', 'LIBRARY', 'RUNTIME'] as const;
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
const DepRef = Schema.Struct({ id: optStr }).pipe(Schema.Array, Schema.optionalKey);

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
                directories: Schema.Array(Schema.Struct(Struct.Record(['source', 'build'], Schema.String))),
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
        paths: Schema.optionalKey(Schema.Struct({ build: Schema.String })),
        artifacts: Paths,
        compileGroups: Schema.Struct({ language: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
        ...Struct.Record(['linkLibraries', 'interfaceLinkLibraries', 'dependencies'], DepRef),
    }),
);
const CMakeFiles = Schema.fromJsonString(Schema.Struct({ inputs: Schema.Array(Schema.Struct({ path: Schema.String, ...Struct.Record(['isGenerated', 'isCMake'], optBool) })) }));
const Toolchains = Schema.fromJsonString(Schema.Struct({ toolchains: Schema.Array(Schema.Struct({ language: Schema.String })) }));
const Cache = Schema.fromJsonString(Schema.Struct({ entries: Schema.Array(Schema.Struct(Struct.Record(['name', 'value'], Schema.String))) }));
const Queries = { 'codemodel-v2': Codemodel, 'cmakeFiles-v1': CMakeFiles, 'toolchains-v1': Toolchains, 'cache-v2': Cache };
const Index = Schema.fromJsonString(Schema.Struct({ reply: Schema.Struct({ [CLIENT]: Schema.Struct(Struct.Record(Struct.keys(Queries), Schema.Struct({ jsonFile: Schema.String }))).pipe(Schema.optionalKey) }) }));
const Overlays = Schema.Struct(Record.map(OVERLAYS, () => Schema.String.pipe(Schema.Array, Schema.optionalKey)));
const Dependencies = Schema.Union([Schema.String, Schema.Struct({ name: Schema.String, platform: optStr })]).pipe(Schema.Array, Schema.optionalKey);
const Registries = Schema.fromJsonString(
    Schema.Struct({
        ...Overlays.fields,
        ...Struct.Record(['configuration', 'vcpkg-configuration'], Schema.optionalKey(Overlays)),
        dependencies: Dependencies,
        'default-features': Schema.Array(Schema.String).pipe(Schema.optionalKey),
        features: Schema.Record(Schema.String, Schema.Struct({ dependencies: Dependencies })).pipe(Schema.optionalKey),
    }),
);
const Port = Schema.fromJsonString(Schema.Struct({ name: Schema.String, dependencies: Dependencies }));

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
                Effect.tap(([, { folder, vcpkg, ninja }]) => Effect.forEach([join(folder, 'CMakeCache.txt'), join(folder, 'CMakeFiles'), ...Option.toArray(ninja).map(() => join(folder, 'build.ninja')), ...Option.toArray(vcpkg).map(Struct.get('installed'))], (p) => fs.access(p), { discard: true })),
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
            const dropUndeclared = Effect.gen({ self: this }, function* () {
                const kept = new Set([cwd, ...NxWorkspace.ancestors(cwd), ...configuration.configures.map(configuration.binaryDir)]);
                yield* Effect.forEach(
                    (yield* NxWorkspace.list(this.records)).filter((entry) => entry.endsWith('.json')),
                    (entry) =>
                        NxWorkspace.decodeFile(RecordFile, entry, { root: this.records }).pipe(
                            Effect.filterOrFail(({ preset: held }) => !configuration.declared.has(held)),
                            Effect.tap(({ folder }) => (kept.has(folder) ? Effect.void : fs.remove(folder, { recursive: true, force: true }))),
                            Effect.andThen(fs.remove(join(this.records, entry), { force: true })),
                            Effect.ignore,
                        ),
                    { ...UNBOUNDED, discard: true },
                );
            });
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
                            Effect.tap(dropUndeclared),
                        ),
                }),
            );
            const { folder, projects, targets, tidy, benchmarks, recorded, vcpkg, installPrefix } = configured;
            const leftOut = Effect.fnUntraced(function* (root: string, name: string) {
                const lists = posix.join(root, CMakeLists.filename);
                const { ports, platforms } = yield* configuration.ports(preset);
                const text = yield* NxWorkspace.read(join(workspaceRoot, lists));
                const installed = yield* vcpkg.pipe(
                    Option.map(({ installed: at, triplet }) =>
                        Effect.map(
                            NxWorkspace.list(join(at, 'vcpkg', 'info')),
                            Array.some((entry) => entry.startsWith(`${name}_`) && entry.endsWith(`_${triplet}.list`)),
                        ),
                    ),
                    Effect.transposeOption,
                    Effect.map(Option.contains(true)),
                );
                const gate = new CMakeLists({ file: lists, text: Option.getOrElse(text, () => '') });
                const unread = recorded.includes(lists) ? `${lists} returns at\n${gate.gate}` : `no add_subdirectory() call reaches ${lists}`;
                const reason = ports.some((port) => port.root === root) ? `vcpkg.json states platform "${platforms[name] ?? ''}"` : unread;
                return installed ? Option.none<string>() : Option.some(`${name}: configure preset ${preset} leaves it out, as ${reason}`);
            });
            return {
                installPrefix,
                member: Effect.fnUntraced(function* ({ name, data: { root } }: ProjectGraphProjectNode) {
                    const own = targets.filter((target) => target.root === root && target.abstract !== true);
                    const added = own.length > 0 || projects.some((project) => project.root === root);
                    const languages = new Set(own.flatMap(({ compileGroups = [] }) => compileGroups.map(Struct.get('language'))));
                    const directories = Array.dedupe([...own.flatMap(({ paths }) => Array.fromNullishOr(paths?.build)).map((at) => resolve(folder, at)), ...projects.filter((project) => project.root === root).map(Struct.get('directory'))]);
                    return {
                        leftOut: added ? Option.none<string>() : yield* leftOut(root, name),
                        targets: Array.dedupe(own.map(Struct.get('name'))),
                        benchmarks: benchmarks.filter((held) => held.root === root).flatMap(Struct.get('executables')),
                        fixesDirs: Array.dedupe(tidy.filter(({ language }) => languages.size === 0 || languages.has(language)).flatMap(({ fixesDir }) => (isAbsolute(fixesDir) ? [fixesDir] : directories.map((directory) => resolve(directory, fixesDir))))),
                    };
                }),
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
    return { manifests, overlay, staged: options.flatMap((option) => Array.fromNullishOr(/^--x-(?:buildtrees|packages)-root=(?<dir>.+)$/v.exec(option)?.groups?.['dir'])) };
});

const named = (dependencies: typeof Dependencies.Type = []) => dependencies.map((dependency) => (Predicate.isString(dependency) ? dependency : dependency.name));
const overlayPorts = Effect.fnUntraced(function* (directories: readonly string[]) {
    const folders = yield* Effect.forEach(directories, (directory) => Effect.map(NxWorkspace.list(directory), (entries) => [directory, ...entries.map((entry) => join(directory, entry))]), UNBOUNDED);
    const found = yield* Effect.forEach(
        folders.flat(),
        Effect.fnUntraced(function* (root) {
            const manifest = join(root, 'vcpkg.json');
            const control = join(root, 'CONTROL');
            const document = Option.map(yield* NxWorkspace.decodeOptionalFile(Port, manifest), ({ name, dependencies }) => ({ root, manifest, name, dependencies: named(dependencies) }));
            return Option.isSome(document) ? document : Option.map(yield* NxWorkspace.read(control), (text) => ({ root, manifest: control, name: /^source:[\t ]*(?<name>\S+)/imv.exec(text)?.groups?.['name'] ?? basename(root), dependencies: Array.empty<string>() }));
        }),
        UNBOUNDED,
    );
    return Array.dedupeWith(Array.getSomes(found), (one, other) => one.name === other.name);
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
    const binaryDir = (name: string) => Option.match(stated('configure', name, 'binaryDir'), { onNone: () => sourceDir, onSome: ({ entry, value }) => resolve(sourceDir, expandFor('configure', name, entry)(value)) });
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
        const directory = resolve(
            sourceDir,
            Option.getOrElse(variable('VCPKG_MANIFEST_DIR'), () => sourceDir),
        );
        const { manifests, overlay, staged } = yield* vcpkgLayout(directory, sourceDir, variable, (key) => configuredEnvironment(name, key));
        const features = Option.toArray(variable('VCPKG_MANIFEST_FEATURES')).flatMap(String.split(';'));
        const defaults = !Option.exists(variable('VCPKG_MANIFEST_NO_DEFAULT_FEATURES'), (held) => /^(?:1|on|true|y|yes)$/iv.test(held));
        const direct = manifests.flatMap(({ document }) => [...named(document.dependencies), ...[...features, ...(defaults ? (document['default-features'] ?? []) : [])].flatMap((feature) => named(document.features?.[feature]?.dependencies))]);
        const [held, files] = yield* Effect.all(
            [
                overlayPorts(overlay['overlay-ports']),
                Effect.all(
                    [
                        traceIncludes(toolchain(name).filter(Predicate.isNotUndefined).filter(isAbsolute)),
                        overlayTriplets(
                            overlay['overlay-triplets'],
                            ['VCPKG_TARGET_TRIPLET', 'VCPKG_HOST_TRIPLET'].flatMap((key) => Option.toArray(variable(key))),
                        ),
                    ],
                    UNBOUNDED,
                ),
            ],
            UNBOUNDED,
        );
        const relative = (at: string) => NxWorkspace.relativize(workspaceRoot, resolve(sourceDir, at));
        const installed = variable('VCPKG_INSTALLED_DIR').pipe(
            Option.getOrElse(() => join(binaryDir(name), 'vcpkg_installed')),
            relative,
        );
        return {
            installed,
            triplet: Option.getOrElse(variable('VCPKG_TARGET_TRIPLET'), () => '*'),
            manifests: manifests.map(({ file }) => relative(file)),
            overlays: overlay['overlay-ports'].map(relative).filter(NxWorkspace.isContained),
            caches: [...(manifests.length === 0 ? [] : [installed]), ...staged.map(relative)],
            sources: [...manifests.map(Struct.get('file')), ...files.flat()].map(relative),
            platforms: Record.fromEntries(
                manifests.flatMap(({ document }) => [document, ...Record.values(document.features ?? {})]).flatMap(({ dependencies = [] }) => dependencies.flatMap((dependency) => (Predicate.isString(dependency) || dependency.platform === undefined ? [] : [[dependency.name, dependency.platform] as const]))),
            ),
            selected: Reach.from(direct, (port) => held.find((each) => each.name === port)?.dependencies ?? []),
            ports: held.map((port) => ({ ...port, root: relative(port.root), manifest: relative(port.manifest) })).filter(({ root }) => NxWorkspace.isWorkspacePath(root)),
        };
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
        binaryDir,
        value: (name: string, key: string) => Option.getOrUndefined(cacheVariable(name, key)),
        outputs: (name: string) => Array.dedupe(OUTPUTS.flatMap((kind) => Option.toArray(cacheVariable(name, `CMAKE_${kind}_OUTPUT_DIRECTORY`)))).map((at) => NxWorkspace.relativize(workspaceRoot, resolve(binaryDir(name), at))),
        compileJobs: (name: string) =>
            Option.gen(function* () {
                const pool = yield* cacheVariable(name, 'CMAKE_JOB_POOL_COMPILE');
                const pools = yield* cacheVariable(name, 'CMAKE_JOB_POOLS');
                return Number((yield* Array.findFirst(pools.split(';'), String.startsWith(`${pool}=`))).slice(pool.length + 1));
            }).pipe(Option.getOrUndefined),
        ports,
        toolchain,
        environmentValue: configuredEnvironment,
        tidy: (name: string) =>
            LANGUAGES.flatMap((language) =>
                cacheVariable(name, `CMAKE_${language}_CLANG_TIDY`)
                    .pipe(Option.filter(String.isNonEmpty), Option.toArray)
                    .map((launcher) => {
                        const { 'config-file': file } = parseArgs({ args: launcher.replaceAll(/(?<=^|;)-(?!-)/gv, '--').split(';'), options: { 'config-file': { type: 'string' } }, strict: false, allowPositionals: true }).values;
                        return { launcher, config: Option.map(Option.liftPredicate(file, Predicate.isString), (at) => NxWorkspace.relativize(workspaceRoot, resolve(binaryDir(name), at))), fixes: Option.exists(cacheVariable(name, `CMAKE_${language}_CLANG_TIDY_EXPORT_FIXES_DIR`), String.isNonEmpty) };
                    }),
            ),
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
        buildJobs: (name: string | undefined) =>
            Option.fromUndefinedOr(name).pipe(
                Option.flatMap((held) => stated('build', held, 'jobs')),
                Option.map(Struct.get('value')),
                Option.filter((jobs) => jobs > 0),
                Option.getOrUndefined,
            ),
        testJobs: (name: string) => Array.findFirst(presetLineage(kinds.test, name), ({ preset }) => Option.fromUndefinedOr(preset.execution?.jobs)).pipe(Option.match({ onNone: () => 1, onSome: (jobs) => (jobs === '' || jobs === 0 ? undefined : jobs) })),
        testEnvironment: (test: string, configure: string) => {
            const effective = mergedEnv('test', test, configure);
            return externalEnv(Record.values(effective).filter(Predicate.isString), new Set(Record.keys(Record.filter(effective, Predicate.isString))));
        },
        record: (folder: string) => join(records, `${hashArray([folder])}.json`),
        environment: Array.dedupe([...externalEnv(read, new Set()), ...Record.values(OVERLAYS)]),
    };
});

const loadReply = Effect.fnUntraced(function* (workspaceRoot: string, cwd: string, located: Effect.Success<ReturnType<typeof locate>>) {
    const read = <S extends Schema.Top>(schema: S, { jsonFile }: { readonly jsonFile: string }) => NxWorkspace.decodeFile(schema, join(located.reply, jsonFile));
    const kinds = yield* Effect.flatMap(read(Index, { jsonFile: located.index }), ({ reply }) => Effect.fromNullishOr(reply[CLIENT]));
    const readQuery = <K extends keyof typeof Queries>(kind: K) => read(Queries[kind], kinds[kind]);
    const [{ paths, configurations }, files, { toolchains }, { entries }] = yield* Effect.all([readQuery('codemodel-v2'), readQuery('cmakeFiles-v1'), readQuery('toolchains-v1'), readQuery('cache-v2')], UNBOUNDED);
    yield* resolve(paths.source) === cwd && resolve(paths.build) === located.folder ? Effect.void : Effect.fail(new Cause.NoSuchElementError(`CMake File API reply at ${located.reply} belongs to ${paths.source} and ${paths.build}`));
    const source = (at: string) => NxWorkspace.relativize(workspaceRoot, resolve(paths.source, at));
    const variable = (name: string) => Option.fromUndefinedOr(entries.find((e) => e.name === name && e.value.length > 0)?.value);
    const vcpkg = Option.all({ manifest: variable('VCPKG_MANIFEST_DIR'), installed: variable('VCPKG_INSTALLED_DIR'), triplet: variable('VCPKG_TARGET_TRIPLET') });
    const inputs = Array.dedupe(files.inputs.filter(({ isGenerated, isCMake }) => isGenerated !== true && isCMake !== true).map(({ path }) => source(path)));
    const [{ directories }] = configurations;
    const projects = configurations[0].projects.flatMap(({ directoryIndexes: [first = -1] }) => Array.fromNullishOr(directories[first]).map((at) => ({ root: source(at.source), directory: resolve(paths.build, at.build) })));
    const targets = yield* Effect.forEach(
        configurations.flatMap((c) => [...c.targets, ...(c.abstractTargets ?? [])]),
        (listed) => Effect.zipWith(read(Target, listed), Effect.fromNullishOr(projects[listed.projectIndex]), (target, { root }) => ({ ...target, root })),
        UNBOUNDED,
    );
    const byId = new Map(targets.map((target) => [target.id, target] as const));
    const linked = targets.flatMap((target) => [...(target.dependencies ?? []), ...(target.linkLibraries ?? []), ...(target.interfaceLinkLibraries ?? [])].flatMap(({ id = '' }) => Array.fromNullishOr(byId.get(id))).map((held) => [target, held] as const));
    const benchmarked = new Set(
        Reach(targets, linked).reach(
            targets.filter(({ name }) => BENCHMARK_TARGETS.has(name)),
            'incoming',
        ),
    );
    return {
        ...located,
        ninja: Option.filter(variable('CMAKE_GENERATOR'), String.startsWith('Ninja')).pipe(Option.flatMap(() => variable('CMAKE_MAKE_PROGRAM'))),
        installPrefix: variable('CMAKE_INSTALL_PREFIX'),
        vcpkg,
        projects,
        recorded: inputs.filter((at) => !Option.exists(vcpkg, ({ installed }) => NxWorkspace.ancestors(at).includes(source(installed)))),
        targets: targets.filter(({ imported }) => imported !== true),
        benchmarks: targets.filter((target) => target.type === 'EXECUTABLE' && target.abstract !== true && benchmarked.has(target)).map(({ root, artifacts = [] }) => ({ root, executables: artifacts.map(({ path }) => resolve(paths.build, path)) })),
        tidy: toolchains.flatMap(({ language }) => (Option.isNone(variable(`CMAKE_${language}_CLANG_TIDY`)) ? [] : Option.toArray(variable(`CMAKE_${language}_CLANG_TIDY_EXPORT_FIXES_DIR`)).map((fixesDir) => ({ language, fixesDir })))),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { CMakeTree };
