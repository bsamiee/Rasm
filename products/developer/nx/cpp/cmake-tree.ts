import { availableParallelism, type } from 'node:os';
import { basename, delimiter, dirname, isAbsolute, join, posix, resolve, sep } from 'node:path';
import process from 'node:process';
import { parseArgs } from 'node:util';
import type { ProjectGraphProjectNode } from '@nx/devkit';
import { findProjectForPath, hashFile, hashObject } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { Reach } from '@rasm/nx/reach';
import { Runtime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { ExitError } from '@rasm/process/errors';
import { Array, Bytes, Cause, Data, Effect, Exit, FileSystem, Function, identity, Match, Option, type PlatformError, Predicate, Record, Ref, Result, Schema, SchemaTransformation, Sink, String, Struct } from 'effect';
import { CMakeLists } from '#/cmake-lists';

// --- [VALUES] --------------------------------------------------------------------------

const CLIENT = `client-${basename(NxWorkspace.readPackageManifest(import.meta.url).name)}`;
const UNBOUNDED = { concurrency: 'unbounded' } as const;
const STEPS = ['configure', 'build', 'test', 'package'] as const;
const MACRO = /\$(?<ns>p?env|vendor)?\{(?<name>[^\}]+)\}/gv;
const ENV_REF = /\$(?<kind>p?env)\{(?<name>\w+)\}/gv;
const OVERLAYS = { 'overlay-ports': 'VCPKG_OVERLAY_PORTS', 'overlay-triplets': 'VCPKG_OVERLAY_TRIPLETS' } as const;
const HOSTS = { darwin: 'Darwin', linux: 'Linux', win32: 'Windows' } as const;
const VCPKG_CACHES = ['VCPKG_DEFAULT_BINARY_CACHE', 'VCPKG_DOWNLOADS', 'X_VCPKG_REGISTRIES_CACHE'] as const;
const LANGUAGES = ['C', 'CXX', 'OBJC', 'OBJCXX'] as const;
const OUTPUTS = ['ARCHIVE', 'LIBRARY', 'RUNTIME'] as const;
const NINJA = { NINJA_STATUS: '[%f/%t] ' } as const;
const STEP = /(?=^\[\d+\/\d+\] )/mv;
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
const Toolchains = Schema.fromJsonString(Schema.Struct({ toolchains: Schema.Array(Schema.Struct({ language: Schema.String })) }));
const Cache = Schema.fromJsonString(Schema.Struct({ entries: Schema.Array(Schema.Struct(Struct.Record(['name', 'value'], Schema.String))) }));
const Queries = { 'codemodel-v2': Codemodel, 'toolchains-v1': Toolchains, 'cache-v2': Cache };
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
const Commands = Schema.Struct({ output: Schema.String }).pipe(Schema.Array, Schema.fromJsonString);
const Port = Schema.fromJsonString(Schema.Struct({ name: Schema.String, dependencies: Dependencies }));

// --- [CONFIGURATION]

class CMakeTree extends Data.Class<{ readonly workspaceRoot: string; readonly tree: string; readonly environment?: Record.ReadonlyRecord<string, string> }> {
    static readonly identity = ['CMAKE_SYSTEM_ENVIRONMENT_ID'] as const;
    static readonly PresetStep = Schema.Struct({ configure: Schema.String.annotate({ description: 'Configure preset run first' }), build: Schema.Array(Schema.String).check(Schema.isMinLength(1)).pipe(Schema.optionalKey).annotate({ description: 'cmake --build preset or folder for the targets of the project' }) });

    get presets() {
        return readPresets(this.workspaceRoot, this.tree, { ...process.env, ...this.environment });
    }
    get shell() {
        return { cwd: join(this.workspaceRoot, this.tree), env: { ...NINJA, ...this.environment } };
    }

    reply(folder: string) {
        return Effect.flatMap(locate(folder), (located) => loadReply(this.workspaceRoot, join(this.workspaceRoot, this.tree), located));
    }

    configure(preset: string, requested?: readonly string[]) {
        const words = requested ?? [];
        const { presets, shell } = this;
        const { cwd } = shell;
        return Effect.gen({ self: this }, function* () {
            const configuration = yield* presets;
            const fs = yield* FileSystem.FileSystem;
            const cliBuildDir = Array.findFirst(words, (word, index) => (word.startsWith('-B') ? Option.liftPredicate(word.length > 2 ? word.slice(2) : (words[index + 1] ?? ''), String.isNonEmpty) : Option.none()));
            const binaryDir = resolve(
                cwd,
                Option.getOrElse(cliBuildDir, () => configuration.binaryDir(preset)),
            );
            const marked = (directory: string) => join(directory, '.cmake', CLIENT, 'basis');
            const basis = configuration.basis(preset);
            const analyzing = configuration.tidy(preset).length > 0;
            yield* Runtime.hold(join(binaryDir, '.cmake', CLIENT, 'build.lock'));
            yield* Effect.forEach(VCPKG_CACHES.flatMap((name) => Array.fromNullishOr(configuration.environmentValue(preset, name))).filter(String.isNonEmpty), (directory) => fs.makeDirectory(resolve(cwd, directory), { recursive: true }), { ...UNBOUNDED, discard: true });
            const compatible = yield* Effect.all([fs.readFileString(marked(binaryDir)), this.reply(binaryDir)]).pipe(
                Effect.filterOrFail(([held, { failed }]) => held === `${preset}\n${basis}` && failed === undefined),
                Effect.map(([, latest]) => latest),
                Effect.tap(({ vcpkg, ninja }) => Effect.forEach([join(binaryDir, 'CMakeCache.txt'), ...Option.toArray(ninja).map(() => join(binaryDir, 'build.ninja')), ...Option.toArray(vcpkg).map(Struct.get('installed'))], (at) => fs.access(at), { discard: true })),
                Effect.option,
            );
            const regenerate = compatible.pipe(
                Option.filter(() => requested === undefined),
                Option.flatMap(({ ninja }) => ninja),
            );
            yield* Option.match(regenerate, {
                onSome: (program) => run([program, '-C', binaryDir, 'build.ninja'], shell),
                onNone: Effect.fnUntraced(function* () {
                    const queryDir = join(binaryDir, '.cmake/api/v1/query', CLIENT);
                    yield* fs.makeDirectory(queryDir, { recursive: true });
                    yield* Effect.forEach(Struct.keys(Queries), (kind) => fs.writeFileString(join(queryDir, kind), ''), { ...UNBOUNDED, discard: true });
                    yield* run(['cmake', '--preset', preset, ...(Option.isNone(compatible) ? ['--fresh'] : []), ...(analyzing ? ['-DCMAKE_EXPORT_COMPILE_COMMANDS=ON'] : []), ...words], { ...shell, stdout: echo(process.stdout), stderr: echo(process.stderr) });
                }),
            });
            const configured = yield* this.reply(binaryDir);
            const settle = Effect.gen(function* () {
                yield* configured.ninja.pipe(
                    Option.map((program) => run([program, '-C', binaryDir, '-t', 'cleandead'], shell)),
                    Effect.transposeOption,
                );
                yield* fs.writeFileString(marked(binaryDir), `${preset}\n${basis}`);
                const parents = Array.dedupe(configuration.configures.map((name) => dirname(configuration.binaryDir(name))));
                const trees = (yield* Effect.forEach(
                    parents,
                    (parent) =>
                        Effect.map(
                            NxWorkspace.list(parent),
                            Array.map((entry) => join(parent, entry)),
                        ),
                    UNBOUNDED,
                )).flat();
                yield* Effect.forEach(trees, (at) => NxWorkspace.read(marked(at)).pipe(Effect.map(Option.filter((held) => !configuration.declared.has(held.slice(0, held.indexOf('\n'))))), Effect.flatMap(Option.match({ onNone: () => Effect.void, onSome: () => fs.remove(at, { recursive: true, force: true }) }))), {
                    ...UNBOUNDED,
                    discard: true,
                });
            });
            yield* Option.exists(compatible, ({ index }) => index === configured.index) ? Effect.void : settle;
            const { folder, projects, targets, tidy, benchmarks, ninja, vcpkg, installPrefix } = configured;
            const located = (at: string) => posix.relative(folder.replaceAll(sep, posix.sep), resolve(folder, at).replaceAll(sep, posix.sep));
            const compiled = analyzing
                ? Option.toArray(yield* NxWorkspace.decodeOptionalFile(Commands, join(folder, 'compile_commands.json')))
                      .flat()
                      .map(({ output }) => located(output))
                : [];
            const folders = new Map(projects.map(({ root, directory }) => [located(directory) || '.', root] as const));
            const artifacts = new Map(targets.flatMap(({ root, artifacts: held = [] }) => held.map(({ path }) => [located(path), root] as const)));
            const query = (...asked: readonly string[]) =>
                ninja.pipe(
                    Effect.fromOption,
                    Effect.flatMap((program) => run([program, '-C', folder, '-f', join(folder, 'build.ninja'), ...asked], shell)),
                    Effect.map(({ stdout }) => Option.some(stdout)),
                    Effect.catchTag(['ExitError', 'NoSuchElementError'], () => Effect.succeedNone),
                );
            const planned = (units: readonly string[]) => Effect.map(query('-n', ...units), (stdout) => Option.map(stdout, (text) => stepsOf(text).map(Struct.get('name'))));
            const installs = Effect.fnUntraced(function* (name: string) {
                const lists = yield* vcpkg.pipe(
                    Option.map(({ installed, triplet }) =>
                        Effect.map(
                            NxWorkspace.list(join(installed, 'vcpkg', 'info')),
                            Array.filter((entry) => entry.startsWith(`${name}_`) && entry.endsWith(`_${triplet}.list`)),
                        ),
                    ),
                    Effect.transposeOption,
                );
                return Option.exists(lists, Array.isReadonlyArrayNonEmpty);
            });
            return {
                installPrefix,
                member: Effect.fnUntraced(function* ({ name, data: { root } }: ProjectGraphProjectNode) {
                    const own = targets.filter((target) => target.root === root && target.abstract !== true);
                    const { directory } = projects.find((project) => project.root === root) ?? {};
                    const languages = new Set(own.flatMap(({ compileGroups = [] }) => compileGroups.map(Struct.get('language'))));
                    const directories = Array.dedupe([...own.flatMap(({ paths }) => Array.fromNullishOr(paths?.build)).map((at) => resolve(folder, at)), ...Array.fromNullishOr(directory)]);
                    yield* directories.length > 0 || (yield* installs(name)) ? Effect.void : Effect.fail(NxError.of({ _tag: 'Unsupported', expected: `a preset providing ${root}`, actual: preset }, name));
                    return {
                        root,
                        directory: directory ?? folder,
                        units: Array.dedupe(
                            own.flatMap((target) => {
                                const objects = compiled.filter(String.startsWith(posix.join(target.paths?.build ?? '.', 'CMakeFiles', `${target.name}.dir/`)));
                                return compiled.length === 0 || target.type === 'UTILITY' ? [target.name] : objects;
                            }),
                        ),
                        benchmarks: benchmarks.filter((held) => held.root === root).flatMap(Struct.get('executables')),
                        fixesDirs: Array.dedupe(tidy.filter(({ language }) => languages.size === 0 || languages.has(language)).flatMap(({ fixesDir }) => (isAbsolute(fixesDir) ? [fixesDir] : directories.map((at) => resolve(at, fixesDir))))),
                    };
                }),
                build: Effect.fnUntraced(function* <M extends { readonly root: string; readonly units: readonly string[] }>(held: readonly string[], members: Array.NonEmptyReadonlyArray<M>, forwarded: readonly string[], report: (member: M, exit: Exit.Exit<string, Error>) => Effect.Effect<unknown> = () => Effect.void) {
                    const units = Array.dedupe(members.flatMap(Struct.get('units')));
                    const total = members.length > 1 ? Option.map(yield* planned(units), tally) : Option.none();
                    const plans = yield* Effect.forEach(members, (member) => Effect.map(Option.isSome(total) ? planned(member.units) : Effect.succeedNone, (plan) => ({ member, plan })), { concurrency: availableParallelism() });
                    const told = (plan: Option.Option<readonly string[]>, ended: ReturnType<typeof stepsOf>) => ended.flatMap(({ name, text }) => (text.trim().includes('\n') && Option.match(plan, { onNone: Function.constTrue, onSome: Array.contains(name) }) ? [text] : [])).join('');
                    const progress = yield* Ref.make({ tail: '', ended: stepsOf('') });
                    const observe = Effect.fnUntraced(function* (chunk: string) {
                        const { ended } = yield* Ref.updateAndGet(progress, ({ tail, ended: earlier }) => {
                            const parts = `${tail}${chunk}`.split(STEP);
                            return { tail: parts.at(-1) ?? '', ended: [...earlier, ...stepsOf(parts.slice(0, -1).join(''))] };
                        });
                        const done = tally(ended.flatMap(({ name, failed }) => (failed.length === 0 ? [name] : [])));
                        const finished = plans.filter(({ plan }) => Option.exists(Option.all([plan, total]), ([names, all]) => names.every((name) => (done[name] ?? 0) >= (all[name] ?? 0))));
                        yield* Effect.forEach(finished, ({ member, plan }) => report(member, Exit.succeed(told(plan, ended))), { discard: true });
                    });
                    const built = yield* run(['cmake', '--build', ...held, '--target', ...units, ...forwarded, ...(Option.isNone(total) ? [] : [...(forwarded.includes('--') ? [] : ['--']), '-k', '0'])], { ...shell, stdout: echo(process.stdout, observe), stderr: echo(process.stderr) }).pipe(
                        Effect.map(Struct.get('stdout')),
                        Effect.exit,
                    );
                    const attribute = Effect.fnUntraced(function* (error: ExitError, { member, plan }: (typeof plans)[number]) {
                        const pending = yield* planned(member.units);
                        const reached = new Set([...member.units, ...(yield* query('-t', 'inputs', ...member.units)).pipe(Option.getOrElse(() => '')).split('\n')]);
                        const steps = stepsOf(error.stdout);
                        const blocking = steps.filter(({ failed }) => failed.some((output) => reached.has(output))).map(({ text, failed: [output = ''] }) => ({ text, root: artifacts.get(located(output)) ?? findProjectForPath(located(output), folders) }));
                        const own = blocking.filter(({ root }) => root === member.root);
                        return yield* Match.value({ finished: Option.exists(pending, Array.isReadonlyArrayEmpty), stopped: own.length === 0 && blocking.some(({ root }) => members.some((each) => each.root === root)) }).pipe(
                            Match.when({ finished: true }, () => Effect.succeed(told(plan, steps))),
                            Match.when({ stopped: true }, () => Effect.interrupt),
                            Match.orElse(() => Effect.fail(blocking.length === 0 ? error : ExitError.of({ ...error, stdout: (own.length === 0 ? blocking : own).map(Struct.get('text')).join('') }))),
                        );
                    });
                    return yield* Effect.forEach(
                        plans,
                        Effect.fnUntraced(function* (each) {
                            const exit = yield* built.pipe(
                                Effect.map((stdout) => told(each.plan, stepsOf(stdout))),
                                Effect.catchTag('ExitError', (error) => (Option.isNone(total) ? Effect.fail(error) : attribute(error, each))),
                                Effect.exit,
                            );
                            yield* report(each.member, exit);
                            return { member: each.member, exit };
                        }),
                    );
                }),
            };
        });
    }

    stage(project: ProjectGraphProjectNode, { configure, build }: typeof CMakeTree.PresetStep.Type, flags: readonly string[]) {
        const { shell } = this;
        return Effect.gen({ self: this }, function* () {
            const fs = yield* FileSystem.FileSystem;
            const configured = yield* this.configure(configure);
            const member = yield* configured.member(project);
            yield* Effect.forEach(build === undefined || member.units.length === 0 ? [] : yield* configured.build(build, [member], []), ({ exit }) => exit, { discard: true });
            const { values } = parseArgs({ args: [...flags], strict: false, options: { prefix: { type: 'string' } } });
            const prefix = resolve(shell.cwd, typeof values.prefix === 'string' ? values.prefix : yield* Effect.fromOption(configured.installPrefix, () => NxError.of({ _tag: 'Missing', expected: 'CMAKE_INSTALL_PREFIX or --prefix' }, project.name)));
            const stage = yield* fs.makeTempDirectoryScoped();
            const windows = process.platform === 'win32';
            const staged = join(stage, windows ? 'payload' : prefix);
            yield* run(['cmake', '--install', member.directory, ...flags, ...(windows ? ['--prefix', staged] : [])], { ...shell, env: { ...shell.env, DESTDIR: windows ? '' : stage } });
            return { prefix, staged };
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const tally = (names: readonly string[]): Record.ReadonlyRecord<string, number> => Record.map(Array.groupBy(names, identity), Array.length);
const stepsOf = (output: string) => output.split(STEP).flatMap((text) => Array.fromNullishOr(/^\[\d+\/\d+\] (?<name>.*)/v.exec(text)?.groups?.['name']).map((name) => ({ name, text, failed: /^FAILED: (?:\[code=\d+\] )?(?<outputs>.*)$/mv.exec(text)?.groups?.['outputs']?.trim().split(' ') ?? [] })));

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

const readPresets = Effect.fnUntraced(function* (workspaceRoot: string, tree: string, variables: Record.ReadonlyRecord<string, string | undefined>) {
    const sourceDir = join(workspaceRoot, tree);
    const hostSystemName = type().replace(/^Windows_NT$/v, 'Windows');
    const baseMacros = (fileDir: string): Record.ReadonlyRecord<string, string> => ({ sourceDir, sourceParentDir: dirname(sourceDir), sourceDirName: basename(sourceDir), fileDir, hostSystemName, pathListSep: delimiter, dollar: '$' });
    const expandMacros = (text: string, macros: Record.ReadonlyRecord<string, string>, values: Record.ReadonlyRecord<string, string | null> = {}, seen: ReadonlySet<string> = new Set()): string =>
        text.replaceAll(MACRO, (macro, ns: string | undefined, key: string) =>
            Match.value(ns).pipe(
                Match.when('penv', () => variables[key] ?? ''),
                Match.when('env', () => (seen.has(key) ? '' : Record.get(values, key).pipe(Option.match({ onNone: () => variables[key] ?? '', onSome: (v) => (v === null ? '' : expandMacros(v, macros, values, new Set(seen).add(key))) })))),
                Match.when(undefined, () => macros[key] ?? macro),
                Match.orElse(() => macro),
            ),
        );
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
    const mergedEnv = (kind: Step, name: string, configureOverride?: string): Record.ReadonlyRecord<string, string | null> => {
        const [self, ...inherited] = presetLineage(kinds[kind], name);
        const configureName = kind === 'configure' ? undefined : (configureOverride ?? stated(kind, name, 'configurePreset').pipe(Option.map(Struct.get('value')), Option.getOrUndefined));
        const inheritConfigure = kind !== 'configure' && configureName !== undefined && !Option.exists(stated(kind, name, 'inheritConfigureEnvironment'), ({ value }) => !value);
        return { ...presetEnvironment(inherited), ...(inheritConfigure && presetEnvironment(presetLineage(kinds.configure, configureName))), ...self?.preset.environment };
    };
    const expandFor = (kind: Step, name: string, origin: PresetEntry, system: string = hostSystemName) => {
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
        const macros: Record.ReadonlyRecord<string, string> = { ...baseMacros(origin.version >= 12 ? origin.fileDir : (kinds[kind].get(name)?.fileDir ?? origin.fileDir)), presetName: name, configurePresetName: configureName, generator, hostSystemName: system };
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
        Option.match(Option.all([Option.fromUndefinedOr(kinds.configure.get(name)), Option.fromUndefinedOr(mergedEnv('configure', name)[key])]), { onNone: () => variables[key], onSome: ([origin, value]) => (value === null ? undefined : expandFor('configure', name, origin)(value)) });
    const binaryDir = (name: string) => Option.match(stated('configure', name, 'binaryDir'), { onNone: () => sourceDir, onSome: ({ entry, value }) => resolve(sourceDir, expandFor('configure', name, entry)(value)) });
    const toolchain = (name: string) =>
        [
            Option.map(stated('configure', name, 'toolchainFile'), ({ entry, value }) => expandFor('configure', name, entry)(value)).pipe(
                Option.orElse(() => cacheVariable(name, 'CMAKE_TOOLCHAIN_FILE')),
                Option.getOrUndefined,
            ),
            Option.getOrUndefined(cacheVariable(name, 'VCPKG_CHAINLOAD_TOOLCHAIN_FILE')),
        ].flatMap((file) => (file !== undefined && isAbsolute(file) ? [file] : []));
    const included = (files: readonly string[]) => Array.dedupe(files.flatMap((file) => CMakeLists.read(workspaceRoot, NxWorkspace.relativize(workspaceRoot, file)).files));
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
        const fs = yield* FileSystem.FileSystem;
        const triplets = yield* Effect.forEach(['VCPKG_TARGET_TRIPLET', 'VCPKG_HOST_TRIPLET'], (key) =>
            Effect.findFirst(
                Option.toArray(variable(key)).flatMap((triplet) => overlay['overlay-triplets'].map((folder) => join(folder, `${triplet}.cmake`))),
                (file) => fs.exists(file),
            ),
        );
        const held = yield* overlayPorts(overlay['overlay-ports']);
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
            sources: [...manifests.map(({ file }) => relative(file)), ...included([...toolchain(name), ...Array.getSomes(triplets)])],
            platforms: Record.fromEntries(
                manifests
                    .flatMap(({ document }) => [document, ...Record.values(document.features ?? {})])
                    .flatMap(({ dependencies = [] }) => dependencies.flatMap((dependency) => (Predicate.isString(dependency) || dependency.platform === undefined ? [] : [[dependency.name, dependency.platform.match(/[!&\(\),\|]|[^\s!&\(\),\|]+/gv) ?? []] as const]))),
            ),
            selected: Reach.from(direct, (port) => held.find((each) => each.name === port)?.dependencies ?? []),
            ports: held.map((port) => ({ ...port, root: relative(port.root), manifest: relative(port.manifest) })).filter(({ root }) => NxWorkspace.isWorkspacePath(root)),
        };
    });
    const visible = (kind: Step, name: string, system?: string): boolean => {
        const [stating] = kinds[kind].get(name)?.preset.condition === null ? [] : presetLineage(kinds[kind], name).flatMap((entry) => Array.fromNullishOr(entry.preset.condition).map((condition) => ({ entry, condition })));
        return (
            kinds[kind].get(name)?.preset.hidden !== true &&
            (stating === undefined || (!collectStrings(stating.condition).some((text) => text.includes('$vendor{')) && evaluateCondition(stating.condition, expandFor(kind, name, stating.entry, system)))) &&
            (kind === 'configure' || Option.exists(stated(kind, name, 'configurePreset'), ({ value }) => visible('configure', value, system)))
        );
    };
    const configures = [...kinds.configure.keys()].filter((name) => visible('configure', name));
    const declared = new Set(kinds.configure.keys());
    const stepFor = (kind: Exclude<Step, 'configure'>, configure: string) => [...kinds[kind].keys()].find((name) => visible(kind, name) && Option.exists(stated(kind, name, 'configurePreset'), ({ value }) => value === configure));
    const plainPlan = (configure: string) => ({ name: configure, configure, build: stepFor('build', configure), test: stepFor('test', configure), package: stepFor('package', configure) });
    const workflows = Record.values(read)
        .flatMap(({ workflowPresets = [] }) => workflowPresets)
        .filter(({ steps }) => steps[0].type === 'configure' && steps.every(({ type: kind, name }) => kinds[kind].has(name) && visible(kind, name)))
        .map(({ name, steps }) => {
            const plain = plainPlan(steps[0].name);
            const pick = (kind: Exclude<Step, 'configure'>) => steps.find((each) => each.type === kind)?.name ?? plain[kind];
            return { ...plain, name: declared.has(name) && name !== plain.configure ? `workflow-${name}` : name, build: pick('build'), test: pick('test'), package: pick('package') };
        });
    return {
        read,
        user,
        tracked: project.map(([file]) => file),
        declared,
        configures,
        planned: [...configures.map((configure) => workflows.find(({ name }) => name === configure) ?? plainPlan(configure)), ...workflows.filter(({ name, configure }) => name !== configure)],
        platforms: Record.collect(HOSTS, (platform, system) => ({ platform, held: [...kinds.configure.keys()].some((name) => visible('configure', name, system)) })).flatMap(({ platform, held }) => (held ? [platform] : [])),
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
        basis: (name: string) => {
            const files = included(toolchain(name)).map((at) => join(workspaceRoot, at));
            const entries = presetLineage(kinds.configure, name);
            const names = [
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
            return hashObject({ entries, variables: Array.dedupe(names).map((key) => [key, variables[key]]), files: files.map((at) => [at, hashFile(at)]) });
        },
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
        environment: Array.dedupe([...externalEnv(read, new Set()), ...Record.values(OVERLAYS)]),
    };
});

const loadReply = Effect.fnUntraced(function* (workspaceRoot: string, cwd: string, located: Effect.Success<ReturnType<typeof locate>>) {
    const read = <S extends Schema.Top>(schema: S, { jsonFile }: { readonly jsonFile: string }) => NxWorkspace.decodeFile(schema, join(located.reply, jsonFile));
    const kinds = yield* Effect.flatMap(read(Index, { jsonFile: located.index }), ({ reply }) => Effect.fromNullishOr(reply[CLIENT]));
    const readQuery = <K extends keyof typeof Queries>(kind: K) => read(Queries[kind], kinds[kind]);
    const [{ paths, configurations }, { toolchains }, { entries }] = yield* Effect.all([readQuery('codemodel-v2'), readQuery('toolchains-v1'), readQuery('cache-v2')], UNBOUNDED);
    yield* resolve(paths.source) === cwd && resolve(paths.build) === located.folder ? Effect.void : Effect.fail(new Cause.NoSuchElementError(`CMake File API reply at ${located.reply} belongs to ${paths.source} and ${paths.build}`));
    const variable = (name: string) => Option.fromUndefinedOr(entries.find((e) => e.name === name && e.value.length > 0)?.value);
    const vcpkg = Option.all({ installed: variable('VCPKG_INSTALLED_DIR'), triplet: variable('VCPKG_TARGET_TRIPLET') });
    const [{ directories }] = configurations;
    const projects = configurations[0].projects.flatMap(({ directoryIndexes: [first = -1] }) => Array.fromNullishOr(directories[first]).map((at) => ({ root: NxWorkspace.relativize(workspaceRoot, resolve(paths.source, at.source)), directory: resolve(paths.build, at.build) })));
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
        targets: targets.filter(({ imported }) => imported !== true),
        benchmarks: targets.filter((target) => target.type === 'EXECUTABLE' && target.abstract !== true && benchmarked.has(target)).map(({ root, artifacts = [] }) => ({ root, executables: artifacts.map(({ path }) => resolve(paths.build, path)) })),
        tidy: toolchains.flatMap(({ language }) => (Option.isNone(variable(`CMAKE_${language}_CLANG_TIDY`)) ? [] : Option.toArray(variable(`CMAKE_${language}_CLANG_TIDY_EXPORT_FIXES_DIR`)).map((fixesDir) => ({ language, fixesDir })))),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { CMakeTree };
