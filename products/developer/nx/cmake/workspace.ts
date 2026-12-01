import { dirname, join, posix, relative, resolve } from 'node:path';
import { env } from 'node:process';
import { normalizePath } from '@nx/devkit';
import { isCI, workspaceDataDirectory } from '@nx/devkit/internal';
import { inside } from '@rasm/nx/inference';
import { spawned } from '@rasm/nx/runtime';
import { Array, Cause, Config, Duration, Effect, FileSystem, Option, Order, Schema, SemVer, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Entry = Effect.Success<ReturnType<typeof evaluated>>;
type Configuration = Entry['configurations'][number];
type Member = Configuration['members'][number];
type Reading = Effect.Success<ReturnType<typeof replied>>;
type Scope = ReturnType<typeof scoped>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'CMakeLists.txt';
const PRESETS = 'CMakePresets.json';
const REGISTRY = { manifest: 'vcpkg.json', configuration: 'vcpkg-configuration.json' } as const;
const KINDS = ['codemodel-v2', 'cmakeFiles-v1', 'toolchains-v1', 'cache-v2'] as const;
const WRITTEN = /^-- Build files have been written to: (?<folder>.+)$/mu;
const QUOTED = /^ {2}"(?<name>.+)"$/gmu;
const ENVIRONMENT = /\$p?env\{(?<name>\w+)\}/gu;
const TIDY = /^CMAKE_(?:C|CXX|OBJC|OBJCXX)_CLANG_TIDY$/u;
const TOKEN = /#\[(?<comment>=*)\[[\s\S]*?\]\k<comment>\]|#[^\n]*|\[(?<bracket>=*)\[[\s\S]*?\]\k<bracket>\]|"(?<quoted>(?:\\[\s\S]|[^"\\])*)"|(?<head>[A-Za-z_]\w*)[ \t]*\(|[^\s()#"]+|[()]/gu;

// --- [MODELS] --------------------------------------------------------------------------

const Timeout = Config.schema(Schema.Finite.check(Schema.isGreaterThan(0)), 'NX_CMAKE_PROJECT_GRAPH_TIMEOUT').pipe(Config.withDefault(isCI() === false ? 120 : 600));
const Preset = Schema.Struct({ name: Schema.String, hidden: Schema.optionalKey(Schema.Boolean), configurePreset: Schema.optionalKey(Schema.String) });
const Presets = Schema.fromJsonString(
    Schema.Struct({
        include: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        buildPresets: Preset.pipe(Schema.Array, Schema.optionalKey),
        testPresets: Preset.pipe(Schema.Array, Schema.optionalKey),
        packagePresets: Preset.pipe(Schema.Array, Schema.optionalKey),
        workflowPresets: Schema.Struct({ name: Schema.String, steps: Schema.NonEmptyArray(Schema.Struct({ type: Schema.Literals(['configure', 'build', 'test', 'package']), name: Schema.String })) }).pipe(Schema.Array, Schema.optionalKey),
    }),
);
const Replied = Schema.Struct({ jsonFile: Schema.String });
const Index = Schema.fromJsonString(Schema.Struct({ cmake: Schema.Struct({ paths: Schema.Struct({ root: Schema.String }) }), reply: Schema.Struct({ 'codemodel-v2': Replied, 'cmakeFiles-v1': Replied, 'toolchains-v1': Replied, 'cache-v2': Replied }) }));
const Listed = Schema.Struct({ id: Schema.String, name: Schema.String, jsonFile: Schema.String, projectIndex: Schema.Int });
const Project = Schema.Struct({ name: Schema.String, directoryIndexes: Schema.NonEmptyArray(Schema.Int), targetIndexes: Schema.Int.pipe(Schema.Array, Schema.optionalKey), abstractTargetIndexes: Schema.Int.pipe(Schema.Array, Schema.optionalKey) });
const Codemodel = Schema.fromJsonString(
    Schema.Struct({
        paths: Schema.Struct({ source: Schema.String, build: Schema.String }),
        configurations: Schema.NonEmptyArray(
            Schema.Struct({
                directories: Schema.Array(Schema.Struct({ source: Schema.String, build: Schema.String, hasInstallRule: Schema.optionalKey(Schema.Boolean) })),
                projects: Schema.Array(Project),
                targets: Schema.Array(Listed),
                abstractTargets: Listed.pipe(Schema.Array, Schema.optionalKey),
            }),
        ),
    }),
);
const Backtraced = Schema.Struct({ nodes: Schema.Array(Schema.Struct({ file: Schema.Int, command: Schema.optionalKey(Schema.Int), parent: Schema.optionalKey(Schema.Int) })), files: Schema.Array(Schema.String) });
const Referenced = Schema.Struct({ id: Schema.optionalKey(Schema.String), backtrace: Schema.optionalKey(Schema.Int) }).pipe(Schema.Array, Schema.optionalKey);
const Sourced = Schema.Struct({ path: Schema.String, isGenerated: Schema.optionalKey(Schema.Boolean) }).pipe(Schema.Array, Schema.optionalKey);
const Target = Schema.fromJsonString(
    Schema.Struct({
        imported: Schema.optionalKey(Schema.Boolean),
        isGeneratorProvided: Schema.optionalKey(Schema.Boolean),
        backtrace: Schema.optionalKey(Schema.Int),
        backtraceGraph: Backtraced,
        artifacts: Schema.Struct({ path: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
        linkLibraries: Referenced,
        compileDependencies: Referenced,
        dependencies: Referenced,
        sources: Sourced,
        interfaceSources: Sourced,
    }),
);
const Inputs = Schema.fromJsonString(
    Schema.Struct({
        inputs: Schema.Array(Schema.Struct({ path: Schema.String, isGenerated: Schema.optionalKey(Schema.Boolean), isExternal: Schema.optionalKey(Schema.Boolean), isCMake: Schema.optionalKey(Schema.Boolean) })),
        globsDependent: Schema.Struct({ expression: Schema.String, recurse: Schema.optionalKey(Schema.Boolean) }).pipe(Schema.Array, Schema.optionalKey),
    }),
);
const Toolchains = Schema.fromJsonString(Schema.Struct({ toolchains: Schema.Array(Schema.Struct({ compiler: Schema.Struct({ path: Schema.optionalKey(Schema.String) }) })) }));
const Cache = Schema.fromJsonString(Schema.Struct({ entries: Schema.Array(Schema.Struct({ name: Schema.String, value: Schema.String })) }));
const Tests = Schema.fromJsonString(Schema.Struct({ backtraceGraph: Backtraced, tests: Schema.Array(Schema.Struct({ backtrace: Schema.optionalKey(Schema.Int) })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const located = (workspaceRoot: string) => (base: string) => (at: string) => normalizePath(relative(workspaceRoot, resolve(base, at))) || '.';

const decoded = <S extends Schema.Decoder<unknown>>(schema: S, file: string, text?: string) =>
    Effect.flatMap(text === undefined ? FileSystem.FileSystem.use((fs) => fs.readFileString(file)) : Effect.succeed(text), Schema.decodeEffect(schema)).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} holds no JSON in the form cmake writes it`)));

const included = (workspaceRoot: string, tree: string, file: string): Effect.Effect<readonly { readonly file: string; readonly text: string; readonly presets: typeof Presets.Type }[], Error, FileSystem.FileSystem> =>
    Effect.gen(function* () {
        const text = yield* FileSystem.FileSystem.use((fs) => fs.readFileString(join(workspaceRoot, file)));
        const presets = yield* decoded(Presets, file, text);
        const nested = yield* Effect.forEach(presets.include ?? [], (at) => {
            const expanded = at.replaceAll('${sourceDir}', join(workspaceRoot, tree)).replaceAll(/\$penv\{(?<name>\w+)\}/gu, (_, name: string) => env[name] ?? '');
            return included(workspaceRoot, tree, located(workspaceRoot)(join(workspaceRoot, posix.dirname(file)))(expanded));
        });
        return [{ file, text, presets }, ...nested.flat()];
    });

const queried = Effect.fnUntraced(function* (workspaceRoot: string) {
    const fs = yield* FileSystem.FileSystem;
    const queries = resolve(workspaceRoot, workspaceDataDirectory, 'cmake');
    yield* fs.makeDirectory(join(queries, 'api', 'v1', 'query'), { recursive: true });
    yield* Effect.forEach(KINDS, (kind) => fs.writeFileString(join(queries, 'api', 'v1', 'query', kind), ''), { discard: true });
    return queries;
});

const rooted =
    (nodes: typeof Backtraced.Type.nodes) =>
    (at: number): number =>
        Option.match(Option.flatMapNullishOr(Array.get(nodes, at), Struct.get('parent')), { onNone: () => at, onSome: rooted(nodes) });

const traced =
    ({ nodes, files }: typeof Backtraced.Type) =>
    (at: number | undefined): Option.Option<string> =>
        Option.fromUndefinedOr(at).pipe(
            Option.map(rooted(nodes)),
            Option.flatMapNullishOr((node) => files[nodes[node]?.file ?? -1]),
        );

const replied = Effect.fnUntraced(function* (folder: string, preset: string, queries: string, seconds: number) {
    const fs = yield* FileSystem.FileSystem;
    const configured = yield* spawned(['cmake', '--preset', preset], { cwd: folder, env: { CMAKE_CONFIG_DIR: queries }, within: Duration.seconds(seconds) });
    const built = yield* Effect.mapError(Effect.fromNullishOr(WRITTEN.exec(configured)?.groups?.['folder']), (cause) => new Cause.UnknownError(cause, `cmake --preset ${preset} printed no build folder`));
    const reply = join(built, '.cmake', 'api', 'v1', 'reply');
    const indexes = (yield* fs.readDirectory(reply)).filter((at) => at.startsWith('index-'));
    const { cmake, reply: kinds } = yield* decoded(Index, join(reply, Array.match(indexes, { onEmpty: () => '', onNonEmpty: Array.max(Order.String) })));
    const [codemodel, files, toolchains, cache, listed] = yield* Effect.all(
        [
            decoded(Codemodel, join(reply, kinds['codemodel-v2'].jsonFile)),
            decoded(Inputs, join(reply, kinds['cmakeFiles-v1'].jsonFile)),
            decoded(Toolchains, join(reply, kinds['toolchains-v1'].jsonFile)),
            decoded(Cache, join(reply, kinds['cache-v2'].jsonFile)),
            Effect.flatMap(spawned(['ctest', '--test-dir', built, '--show-only=json-v1'], { cwd: folder, within: Duration.seconds(seconds) }), (printed) => decoded(Tests, `ctest --test-dir ${built}`, printed)),
        ],
        { concurrency: 'unbounded' },
    );
    const held = Array.dedupeWith(
        codemodel.configurations.flatMap(({ targets, abstractTargets = [] }) => [...targets, ...abstractTargets]),
        (left, right) => left.jsonFile === right.jsonFile,
    );
    const targets = new Map(yield* Effect.forEach(held, ({ jsonFile }) => Effect.map(decoded(Target, join(reply, jsonFile)), (target) => [jsonFile, target] as const), { concurrency: 'unbounded' }));
    const tested = Array.dedupe(Array.getSomes(listed.tests.map(({ backtrace }) => traced(listed.backtraceGraph)(backtrace))).map(dirname));
    return { root: cmake.paths.root, codemodel, files, toolchains, cache, targets, tested };
});

const commanded = ({ isGeneratorProvided, imported, backtrace, backtraceGraph }: typeof Target.Type) => isGeneratorProvided !== true && imported !== true && (backtrace === undefined || backtraceGraph.nodes[backtrace]?.command !== undefined);

const scoped = (workspaceRoot: string, { codemodel, targets }: Reading) => {
    const [source, built] = [located(workspaceRoot)(codemodel.paths.source), located(workspaceRoot)(codemodel.paths.build)];
    const folder = built('.');
    const [first, ...others] = codemodel.configurations;
    const read = (held: typeof Listed.Type) => Option.filter(Option.fromUndefinedOr(targets.get(held.jsonFile)), commanded);
    return {
        source,
        built,
        folder,
        first,
        others,
        read,
        installed: (held: typeof Listed.Type) =>
            Option.fromUndefinedOr(targets.get(held.jsonFile)).pipe(
                Option.filter(({ imported }) => imported === true),
                Option.map(({ artifacts = [] }) => artifacts.map(({ path }) => built(path)).filter(inside(folder))),
            ),
        owned: (at: string) => inside('.')(at) && !inside(folder)(at),
        ids: new Map([...first.targets, ...(first.abstractTargets ?? [])].map((held) => [held.id, held] as const)),
        closures: new Map(first.targets.map((held) => [held.id, new Set(Option.toArray(read(held)).flatMap(({ dependencies = [] }) => dependencies.flatMap(({ id }) => Array.fromNullishOr(id))))] as const)),
        tops: first.projects.map(({ directoryIndexes }) => Option.map(Array.get(first.directories, Array.headNonEmpty(directoryIndexes)), (top) => ({ root: source(top.source), directory: built(top.build) }))),
    };
};

const sourced = (scope: Scope, files: typeof Sourced.Type = []) => files.filter(({ isGenerated }) => isGenerated !== true).map(({ path }) => scope.source(path));

const reduced = (scope: Scope, references: typeof Referenced.Type = []) =>
    references.filter(
        ({ id }) =>
            !references.some(
                (other) =>
                    other.id !== id &&
                    Option.exists(
                        Option.flatMapNullishOr(Option.fromUndefinedOr(other.id), (key) => scope.closures.get(key)),
                        (held) => held.has(id ?? ''),
                    ),
            ),
    );

const referenced = (scope: Scope, index: number) => (target: typeof Target.Type) =>
    [...(target.linkLibraries ?? []), ...(target.compileDependencies ?? []), ...reduced(scope, target.dependencies)].flatMap(({ id, backtrace }) =>
        Option.fromUndefinedOr(id).pipe(
            Option.flatMapNullishOr((key) => scope.ids.get(key)),
            Option.filter((other) => other.projectIndex !== index),
            Option.flatMap((other) => Option.map(scope.read(other), (found) => ({ other, found, file: Option.filter(Option.map(traced(target.backtraceGraph)(backtrace), scope.source), scope.owned) }))),
            Option.toArray,
        ),
    );

const produced = (scope: Scope, buildable: ReadonlySet<string>) =>
    [scope.first, ...scope.others]
        .flatMap(({ targets }) => targets.filter(({ id }) => buildable.has(id)))
        .flatMap((held) => Option.toArray(scope.read(held)))
        .flatMap(({ artifacts = [] }) => artifacts.map(({ path }) => scope.built(path)));

const member = (scope: Scope, tested: ReadonlySet<string>) => (project: typeof Project.Type, index: number) =>
    Option.flatten(Array.get(scope.tops, index)).pipe(
        Option.filter(({ root }) => scope.owned(root)),
        Option.map(({ root, directory }) => {
            const own = (project.targetIndexes ?? []).flatMap((at) => Array.fromNullishOr(scope.first.targets[at]));
            const abstract = (project.abstractTargetIndexes ?? []).flatMap((at) => Array.fromNullishOr(scope.first.abstractTargets?.[at]));
            const made = [...own, ...abstract].flatMap((held) => Option.toArray(scope.read(held)).map((target) => ({ held, target })));
            const buildable = new Set(made.filter(({ held }) => own.includes(held)).map(({ held }) => held.id));
            const installed = Option.all(abstract.map(scope.installed)).pipe(
                Option.filter(() => Array.isReadonlyArrayEmpty(own)),
                Option.map(Array.flatten),
                Option.getOrElse(Array.empty<string>),
            );
            const linked = made.flatMap(({ target }) => referenced(scope, index)(target));
            const routes = linked.flatMap(({ other, file }) =>
                Array.get(scope.tops, other.projectIndex).pipe(
                    Option.flatten,
                    Option.map((to) => ({ root: to.root, file: Option.getOrUndefined(file) })),
                    Option.toArray,
                ),
            );
            return {
                name: project.name,
                root,
                directory,
                top: index === 0,
                targets: Array.dedupe(own.filter(({ id }) => buildable.has(id)).map(Struct.get('name'))),
                artifacts: Array.dedupe([...produced(scope, buildable), ...installed]),
                install: project.directoryIndexes.some((at) => scope.first.directories[at]?.hasInstallRule === true),
                tested: project.directoryIndexes.some((at) => Option.exists(Array.get(scope.first.directories, at), (held) => tested.has(scope.source(held.source)) || tested.has(scope.built(held.build)))),
                inputs: Array.dedupe([...made.flatMap(({ target }) => [...sourced(scope, target.sources), ...sourced(scope, target.interfaceSources), ...target.backtraceGraph.files.map(scope.source)]), ...linked.flatMap(({ found }) => sourced(scope, found.interfaceSources))]).filter(
                    (file) => scope.owned(file) && !inside(root)(file),
                ),
                links: Array.dedupeWith(routes, (left, right) => left.root === right.root).filter((link) => link.root !== root && scope.owned(link.root)),
            };
        }),
    );

const configured = Effect.fnUntraced(function* (workspaceRoot: string, plan: { readonly name: string; readonly configure: string; readonly build?: string | undefined; readonly test?: string | undefined; readonly package?: string | undefined }, reading: Reading) {
    const fs = yield* FileSystem.FileSystem;
    const scope = scoped(workspaceRoot, reading);
    const members = Array.getSomes(scope.first.projects.map(member(scope, new Set(plan.test === undefined ? [] : reading.tested.map((at) => located(workspaceRoot)(at)('.'))))));
    const packed = new Set(yield* Effect.filter(members.map(Struct.get('directory')), (directory) => fs.exists(join(workspaceRoot, directory, 'CPackConfig.cmake')), { concurrency: 'unbounded' }));
    return {
        ...plan,
        folder: scope.folder,
        tidy: reading.cache.entries.filter(({ name, value }) => TIDY.test(name) && value !== '').map(({ name, value }) => ({ variable: name, launcher: value.split(';') })),
        database: yield* fs.exists(join(workspaceRoot, scope.folder, 'compile_commands.json')),
        inputs: Array.dedupe(reading.files.inputs.filter(({ isGenerated, isExternal, isCMake }) => isGenerated !== true && isExternal !== true && isCMake !== true).map(({ path }) => scope.source(path))).filter(scope.owned),
        members: members.map((held) => ({ ...held, packed: packed.has(held.directory) })),
    };
});

const evaluated = Effect.fnUntraced(function* (workspaceRoot: string, file: string) {
    const fs = yield* FileSystem.FileSystem;
    const tree = posix.dirname(file);
    const cwd = join(workspaceRoot, tree);
    const user = posix.join(tree, 'CMakeUserPresets.json');
    const read = Array.dedupeWith((yield* Effect.forEach([file, ...((yield* fs.exists(join(workspaceRoot, user))) ? [user] : [])], (at) => included(workspaceRoot, tree, at))).flat(), (left, right) => left.file === right.file);
    const named = (key: 'buildPresets' | 'testPresets' | 'packagePresets', configure: string) => Option.getOrUndefined(Array.findFirst(read, ({ presets }) => Array.findFirst(presets[key] ?? [], (preset) => (preset.hidden !== true && preset.configurePreset === configure ? Option.some(preset.name) : Option.none()))));
    const workflows = read.flatMap(({ presets }) => presets.workflowPresets ?? []);
    const shown = new Set((yield* spawned(['cmake', `--list-presets=${Array.isReadonlyArrayNonEmpty(workflows) ? 'workflow' : 'configure'}`], { cwd })).matchAll(QUOTED).flatMap(({ groups }) => Array.fromNullishOr(groups?.['name'])));
    const planned = Array.isReadonlyArrayNonEmpty(workflows)
        ? workflows
              .filter(({ name }) => shown.has(name))
              .map(({ name, steps }) => {
                  const step = (type: (typeof steps)[number]['type']) => steps.find((each) => each.type === type)?.name;
                  const configure = Array.headNonEmpty(steps).name;
                  return { name, configure, build: step('build'), test: step('test'), package: step('package') ?? named('packagePresets', configure) };
              })
        : [...shown].map((configure) => ({ name: configure, configure, build: named('buildPresets', configure), test: named('testPresets', configure), package: named('packagePresets', configure) }));
    const [queries, seconds] = yield* Effect.all([queried(workspaceRoot), Timeout]);
    const readings = yield* Effect.forEach(Array.dedupe(planned.map(Struct.get('configure'))), (preset) => Effect.map(replied(cwd, preset, queries, seconds), (reading) => ({ preset, reading })), { concurrency: 'unbounded' });
    const configurations = yield* Effect.forEach(planned, (plan) => Effect.flatMap(Effect.fromOption(Array.findFirst(readings, ({ preset }) => preset === plan.configure)), ({ reading }) => configured(workspaceRoot, plan, reading)), { concurrency: 'unbounded' });
    const presets = read.map(Struct.get('file'));
    return {
        tree,
        presets,
        sources: Array.dedupe([...presets, ...configurations.flatMap(({ inputs }) => inputs)]),
        installed: Array.dedupe(
            readings.flatMap(({ reading: { root, files, toolchains } }) => [...files.inputs.filter(({ isExternal, isCMake, path }) => isExternal === true && isCMake !== true && !inside(root)(path)).map(Struct.get('path')), ...toolchains.toolchains.flatMap(({ compiler }) => Array.fromNullishOr(compiler.path))]),
        ),
        globbed: Array.dedupe(readings.flatMap(({ reading }) => (reading.files.globsDependent ?? []).map(({ expression, recurse }) => located(workspaceRoot)(dirname(expression))(recurse === true ? posix.join('**', posix.basename(expression)) : posix.basename(expression))))).filter(inside('.')),
        variables: Array.dedupe(read.flatMap(({ text }) => [...text.matchAll(ENVIRONMENT)].flatMap(({ groups }) => Array.fromNullishOr(groups?.['name'])))),
        configurations,
    };
});

const tokens = (text: string) => {
    const [, read] = Array.mapAccum(
        text.matchAll(TOKEN).filter(([token]) => !token.startsWith('#')),
        { depth: 0, call: -1 },
        ({ depth, call }, { 0: token, index, groups = {} }) => {
            const opened = depth === 0 && groups['head'] !== undefined;
            const value = groups['head'] ?? groups['quoted'] ?? token;
            const start = index + (groups['quoted'] === undefined ? 0 : 1);
            return [
                { depth: Math.max(0, depth + Number(token.endsWith('(')) - Number(token === ')')), call: opened ? call + 1 : call },
                { call: opened ? call + 1 : call, head: opened ? value.toLowerCase() : undefined, argument: depth > 0 && token !== '(' && token !== ')' ? { value, start, end: start + value.length } : undefined },
            ] as const;
        },
    );
    return read;
};

const findVersion = (text: string, at: string) => {
    const read = tokens(text);
    return Array.findFirst(read, ({ head }) => head === 'project').pipe(
        Option.map(({ call }) => read.filter((token) => token.call === call).flatMap(({ argument }) => Array.fromNullishOr(argument))),
        Option.flatMap((args) => Array.findFirst(args, ({ value }, index) => (value === 'VERSION' ? Array.get(args, index + 1) : Option.none()))),
        Effect.fromOption,
        Effect.mapError((cause) => new Cause.UnknownError(cause, `${at} states no VERSION in a project() call, which nx release reads and writes`)),
    );
};

const writeVersion = Effect.fnUntraced(function* (text: string, version: string, at: string) {
    yield* Effect.fromResult(SemVer.parse(version)).pipe(
        Effect.filterOrFail((parsed) => !(SemVer.isPrerelease(parsed) || SemVer.hasBuild(parsed))),
        Effect.mapError((cause) => new Cause.UnknownError(cause, `${at} takes a major.minor.patch version alone in project(VERSION), which ${version} is not`)),
    );
    const { start, end } = yield* findVersion(text, at);
    return `${text.slice(0, start)}${version}${text.slice(end)}`;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Configuration, type Entry, evaluated, findVersion, MANIFEST, type Member, PRESETS, queried, REGISTRY, replied, Timeout, writeVersion };
