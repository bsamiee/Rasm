import { type as system } from 'node:os';
import { basename, delimiter, dirname, join, posix, relative, resolve } from 'node:path';
import { env } from 'node:process';
import { hashArray, normalizePath } from '@nx/devkit';
import { findProjectForPath } from '@nx/devkit/internal';
import { inside } from '@rasm/nx/files';
import { spawned } from '@rasm/nx/runtime';
import { Array, Cause, Effect, FileSystem, Function, Option, Order, Record, Result, Schema, SemVer, Stdio, String, Struct } from 'effect';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import plugin from '#/package.json' with { type: 'json' };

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
const OVERLAYS = 'VCPKG_OVERLAY_PORTS';
const CLIENT = `client-${posix.basename(plugin.name)}`;
const API = ['.cmake', 'api', 'v1'] as const;
const WRITTEN = /^-- Build files have been written to: (?<folder>.+)$/mu;
const SECTION = /^Available (?<kind>\w+) presets:$(?<names>(?:\s+^ {2}.+$)+)/gmu;
const LISTED = /^ {2}"(?<name>.+?)"(?: +- .*)?$/gmu;
const MACRO = /\$(?<namespace>penv)?\{(?<name>\w+)\}/gu;
const ENVIRONMENT = /\$p?env\{(?<name>\w+)\}/gu;
const REFERENCE = /\$(?:ENV|CACHE)?\{/u;
const TOKEN = /#\[(?<comment>=*)\[[\s\S]*?\]\k<comment>\]|#[^\n]*|\[(?<bracket>=*)\[[\s\S]*?\]\k<bracket>\]|"(?<quoted>(?:\\[\s\S]|[^"\\])*)"|(?<head>[A-Za-z_]\w*)[ \t]*\(|[^\s()#"]+|[()]/gu;

// --- [MODELS] --------------------------------------------------------------------------

const Preset = Schema.Struct({ name: Schema.String, configurePreset: Schema.optionalKey(Schema.String), inherits: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.String)])) });
const Presets = Schema.fromJsonString(
    Schema.Struct({
        include: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        build: Preset.pipe(Schema.Array, Schema.optionalKey),
        test: Preset.pipe(Schema.Array, Schema.optionalKey),
        package: Preset.pipe(Schema.Array, Schema.optionalKey),
        workflow: Schema.Struct({ name: Schema.String, steps: Schema.NonEmptyArray(Schema.Struct({ type: Schema.Literals(['configure', 'build', 'test', 'package']), name: Schema.String })) }).pipe(Schema.Array, Schema.optionalKey),
    }).pipe(Schema.encodeKeys({ build: 'buildPresets', test: 'testPresets', package: 'packagePresets', workflow: 'workflowPresets' })),
);
const Recorded = Schema.fromJsonString(Schema.Struct({ folder: Schema.String }));
const Replied = Schema.Struct({ jsonFile: Schema.String });
const Kinds = Schema.Struct({ 'codemodel-v2': Replied, 'cmakeFiles-v1': Replied, 'toolchains-v1': Replied, 'cache-v2': Replied });
const Index = Schema.fromJsonString(Schema.Struct({ reply: Schema.Struct({ [CLIENT]: Schema.optionalKey(Kinds) }) }));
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
        compileGroups: Schema.Struct({ language: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
        linkLibraries: Referenced,
        interfaceLinkLibraries: Referenced,
        compileDependencies: Referenced,
        interfaceCompileDependencies: Referenced,
        dependencies: Referenced,
        sources: Sourced,
        interfaceSources: Sourced,
    }),
);
const Inputs = Schema.fromJsonString(
    Schema.Struct({
        inputs: Schema.Array(Schema.Struct({ path: Schema.String, isGenerated: Schema.optionalKey(Schema.Boolean), isCMake: Schema.optionalKey(Schema.Boolean) })),
        globsDependent: Schema.Struct({ expression: Schema.String, recurse: Schema.optionalKey(Schema.Boolean), relative: Schema.optionalKey(Schema.String), paths: Schema.Array(Schema.String) }).pipe(Schema.Array, Schema.optionalKey),
    }),
);
const Toolchains = Schema.fromJsonString(Schema.Struct({ toolchains: Schema.Array(Schema.Struct({ language: Schema.String })) }));
const Cache = Schema.fromJsonString(Schema.Struct({ entries: Schema.Array(Schema.Struct({ name: Schema.String, value: Schema.String })) }));
const Tests = Schema.fromJsonString(Schema.Struct({ backtraceGraph: Backtraced, tests: Schema.Array(Schema.Struct({ backtrace: Schema.optionalKey(Schema.Int) })) }));
const Overlays = Schema.Struct({ 'overlay-ports': Schema.String.pipe(Schema.Array, Schema.optionalKey) });
const Manifest = Schema.fromJsonString(Schema.Struct({ 'vcpkg-configuration': Schema.optionalKey(Overlays) }));
const Settings = Schema.fromJsonString(Overlays);
const Port = Schema.fromJsonString(Schema.Struct({ name: Schema.String }));
const Installed = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Struct({ package_name: Schema.String, triplet: Schema.String })));
const Owned = Schema.fromJsonString(Schema.Struct({ results: Schema.Record(Schema.String, Schema.Struct({ owns: Schema.Array(Schema.String) })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const located = (workspaceRoot: string) => (base: string) => (at: string) => normalizePath(relative(workspaceRoot, resolve(base, at))) || '.';

const decoded =
    <S extends Schema.Decoder<unknown>>(schema: S, subject: string) =>
    (text: string) =>
        Effect.mapError(Schema.decodeEffect(schema)(text), (cause) => new Cause.UnknownError(cause, `${subject} holds no JSON in the form ${plugin.name} reads`));

const loaded = <S extends Schema.Decoder<unknown>>(schema: S, file: string) =>
    Effect.flatMap(
        FileSystem.FileSystem.use((fs) => fs.readFileString(file)),
        decoded(schema, file),
    );

const included = (workspaceRoot: string, tree: string, file: string): Effect.Effect<readonly { readonly file: string; readonly text: string; readonly presets: typeof Presets.Type }[], Error, FileSystem.FileSystem> =>
    Effect.gen(function* () {
        const text = yield* FileSystem.FileSystem.use((fs) => fs.readFileString(join(workspaceRoot, file)));
        const presets = yield* decoded(Presets, file)(text);
        const [source, folder] = [join(workspaceRoot, tree), join(workspaceRoot, posix.dirname(file))];
        const macros: Readonly<Record<string, string>> = { sourceDir: source, sourceParentDir: dirname(source), sourceDirName: basename(source), fileDir: folder, hostSystemName: system().replace(/^Windows_NT$/u, 'Windows'), pathListSep: delimiter, dollar: '$' };
        const nested = yield* Effect.forEach(presets.include ?? [], (at) => included(workspaceRoot, tree, located(workspaceRoot)(folder)(at.replaceAll(MACRO, (macro, penv: string | undefined, name: string) => (penv === undefined ? (macros[name] ?? macro) : (env[name] ?? ''))))));
        return [{ file, text, presets }, ...nested.flat()];
    });

const recorded = (workspaceRoot: string, tree: string, preset: string) => join(workspaceDataDirectoryForWorkspace(workspaceRoot), 'cmake', `${hashArray([tree, preset])}.json`);

const folderOf = (workspaceRoot: string, tree: string, preset: string) =>
    loaded(Recorded, recorded(workspaceRoot, tree, preset)).pipe(
        Effect.map(({ folder }) => Option.some(resolve(workspaceRoot, folder))),
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
    );

const stamped = Effect.fnUntraced(function* (folder: string) {
    const fs = yield* FileSystem.FileSystem;
    const reply = join(folder, ...API, 'reply');
    const names = yield* fs.readDirectory(reply).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())));
    const newest = (prefix: string) =>
        Array.match(
            Array.filterMap(names, (name) => (name.startsWith(prefix) ? Result.succeed(name.slice(prefix.length)) : Result.failVoid)),
            { onEmpty: () => Option.none<string>(), onNonEmpty: (stamps) => Option.some(Array.max(stamps, Order.String)) },
        );
    const [index, error] = [newest('index-'), newest('error-')];
    return {
        reply,
        index: Option.map(index, (stamp) => join(reply, `index-${stamp}`)),
        failed: Option.map(
            Option.filter(error, (stamp) => Option.exists(index, (kept) => Order.isGreaterThan(Order.String)(stamp, kept))),
            (stamp) => join(reply, `error-${stamp}`),
        ),
    };
});

const indexed = Effect.fnUntraced(function* (folder: string) {
    const { reply, index, failed } = yield* stamped(folder);
    const read = yield* Effect.transposeOption(Option.map(index, (file) => loaded(Index, file)));
    return Option.map(
        Option.flatMapNullishOr(read, ({ reply: replies }) => replies[CLIENT]),
        (kinds) => ({ folder, reply, kinds, failed }),
    );
});

const held = Effect.fnUntraced(function* (workspaceRoot: string, tree: string, preset: string) {
    const folder = yield* folderOf(workspaceRoot, tree, preset);
    const index = yield* Effect.transposeOption(Option.map(folder, indexed));
    return Option.map(Option.flatten(index), (read) => ({ preset, ...read }));
});

const watched = Effect.fnUntraced(function* (workspaceRoot: string, { tree, configures }: { readonly tree: string; readonly configures: readonly string[] }) {
    return yield* Effect.forEach(
        configures,
        Effect.fnUntraced(function* (preset) {
            const folder = yield* folderOf(workspaceRoot, tree, preset);
            const seen = yield* Effect.transposeOption(Option.map(folder, stamped));
            return [preset, ...Option.toArray(folder), ...Option.toArray(Option.flatMap(seen, Struct.get('index'))), ...Option.toArray(Option.flatMap(seen, Struct.get('failed')))].join(' ');
        }),
    );
});

const answered = (folder: string) => Effect.flatMap(indexed(folder), (found) => Effect.mapError(Effect.fromOption(found), (cause) => new Cause.UnknownError(cause, `${folder} holds no File API reply ${CLIENT} asked for`)));

const cached = Effect.fnUntraced(function* (reply: string, kinds: typeof Kinds.Type) {
    const [toolchains, cache] = yield* Effect.all([loaded(Toolchains, join(reply, kinds['toolchains-v1'].jsonFile)), loaded(Cache, join(reply, kinds['cache-v2'].jsonFile))], { concurrency: 'unbounded' });
    const variables = new Map(cache.entries.map(({ name, value }) => [name, value] as const));
    const variable = (name: string) => Option.filter(Option.fromUndefinedOr(variables.get(name)), String.isNonEmpty);
    const tidy = toolchains.toolchains.map(({ language }) => ({ language, variable: `CMAKE_${language}_CLANG_TIDY` })).flatMap((row) => Option.toArray(variable(row.variable)).map((value) => ({ ...row, launcher: value.split(';') })));
    return { variable, tidy };
});

const launched = (folder: string) => Effect.flatMap(answered(folder), ({ reply, kinds }) => Effect.map(cached(reply, kinds), Struct.get('tidy')));

const flag = (launcher: readonly string[], name: string) => {
    const pattern = new RegExp(`^--?${RegExp.escape(name)}(?:=(?<value>.*))?$`, 'u');
    return Array.findFirst(launcher, (word, index) => Option.flatMapNullishOr(Option.fromUndefinedOr(pattern.exec(word)?.groups), ({ value }) => value ?? launcher[index + 1]));
};

const configure = Effect.fnUntraced(function* (workspaceRoot: string, tree: string, preset: string, words: readonly string[]) {
    const [fs, stdio] = yield* Effect.all([FileSystem.FileSystem, Stdio.Stdio]);
    const run = (argv: Array.NonEmptyReadonlyArray<string>) => spawned(argv, { cwd: join(workspaceRoot, tree), tee: stdio.stdout({ endOnDone: false }), stderr: 'inherit' });
    const printed = yield* run(['cmake', '--preset', preset, ...words]);
    const folder = yield* Effect.mapError(Effect.fromNullishOr(WRITTEN.exec(printed)?.groups?.['folder']), (cause) => new Cause.UnknownError(cause, `cmake --preset ${preset} printed no build folder`));
    const queries = join(folder, ...API, 'query', CLIENT);
    const missing = yield* Effect.filter(Record.keys(Kinds.fields), (kind) => Effect.map(fs.exists(join(queries, kind)), (asked) => !asked));
    yield* Effect.when(fs.makeDirectory(queries, { recursive: true }).pipe(Effect.andThen(Effect.forEach(missing, (kind) => fs.writeFileString(join(queries, kind), ''), { discard: true })), Effect.andThen(run(['cmake', folder]))), Effect.succeed(Array.isReadonlyArrayNonEmpty(missing)));
    const file = recorded(workspaceRoot, tree, preset);
    yield* fs.makeDirectory(dirname(file), { recursive: true });
    yield* fs.writeFileString(file, yield* Effect.orDie(Schema.encodeEffect(Recorded)({ folder: located(workspaceRoot)(workspaceRoot)(folder) })));
    return folder;
});

const overlaid = Effect.fnUntraced(function* (manifest: string) {
    const read = <S extends Schema.Decoder<unknown>>(schema: S, file: string) =>
        loaded(schema, join(manifest, file)).pipe(
            Effect.asSome,
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        );
    const [embedded, separate] = yield* Effect.all([read(Manifest, REGISTRY.manifest), read(Settings, REGISTRY.configuration)], { concurrency: 'unbounded' });
    return [...Option.toArray(Option.flatMapNullishOr(embedded, (stated) => stated['vcpkg-configuration']?.['overlay-ports'])), ...Option.toArray(Option.flatMapNullishOr(separate, Struct.get('overlay-ports')))].flat().map((at) => resolve(manifest, at));
});

const portOf = (name: string) => (folder: string) =>
    loaded(Port, join(folder, REGISTRY.manifest)).pipe(
        Effect.map((port) => (port.name === name ? Result.succeed({ name, root: folder }) : Result.failVoid)),
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Result.failVoid)),
    );

const ported = Effect.fnUntraced(function* ({ manifest, installed, triplet, overlays }: { readonly manifest: string; readonly installed: string; readonly triplet: string; readonly overlays: string }, cwd: string) {
    const searched = [...[...overlays.split(';'), ...(env[OVERLAYS] ?? '').split(delimiter)].filter(String.isNonEmpty).map((at) => resolve(cwd, at)), ...(yield* overlaid(manifest))];
    const names = yield* Array.match(searched, {
        onEmpty: () => Effect.succeed(Array.empty<string>()),
        onNonEmpty: () =>
            spawned(['vcpkg', 'list', '--x-json', '--x-wait-for-lock', `--x-install-root=${installed}`], { cwd }).pipe(
                Effect.flatMap(decoded(Installed, `vcpkg list --x-install-root=${installed}`)),
                Effect.map((listed) =>
                    Array.dedupe(
                        Record.values(listed)
                            .filter((spec) => spec.triplet === triplet)
                            .map(Struct.get('package_name')),
                    ),
                ),
            ),
    });
    const found = yield* Effect.filterMapEffect(
        names,
        (name) =>
            Effect.map(
                Effect.findFirstFilter(
                    searched.flatMap((overlay) => [overlay, join(overlay, name)]),
                    portOf(name),
                ),
                Result.fromOption(Function.constVoid),
            ),
        { concurrency: 'unbounded' },
    );
    const owned = yield* Array.match(found, {
        onEmpty: () => Effect.succeed(Record.empty<string, { readonly owns: readonly string[] }>()),
        onNonEmpty: (ports) =>
            spawned(['vcpkg', 'x-package-info', '--x-installed', '--x-json', '--x-wait-for-lock', `--x-install-root=${installed}`, ...ports.map(({ name }) => `${name}:${triplet}`)], { cwd }).pipe(Effect.flatMap(decoded(Owned, `vcpkg x-package-info --x-install-root=${installed}`)), Effect.map(Struct.get('results'))),
    });
    return {
        installed,
        ports: found.map(({ name, root }) => ({ name, root, artifacts: (owned[`${name}:${triplet}`]?.owns ?? []).filter((entry) => !entry.endsWith('/')).map((entry) => join(installed, entry)) })),
    };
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

const modeled = Effect.fnUntraced(function* (reply: string, kinds: typeof Kinds.Type) {
    const codemodel = yield* loaded(Codemodel, join(reply, kinds['codemodel-v2'].jsonFile));
    const reached = Array.dedupeWith(
        codemodel.configurations.flatMap(({ targets, abstractTargets = [] }) => [...targets, ...abstractTargets]),
        (left, right) => left.jsonFile === right.jsonFile,
    );
    const targets = new Map(yield* Effect.forEach(reached, ({ jsonFile }) => Effect.map(loaded(Target, join(reply, jsonFile)), (target) => [jsonFile, target] as const), { concurrency: 'unbounded' }));
    return { codemodel, targets };
});

const replied = Effect.fnUntraced(function* ({ folder, reply, kinds }: { readonly folder: string; readonly reply: string; readonly kinds: typeof Kinds.Type }, cwd: string) {
    const [model, files, { variable, tidy }, tests] = yield* Effect.all([modeled(reply, kinds), loaded(Inputs, join(reply, kinds['cmakeFiles-v1'].jsonFile)), cached(reply, kinds), Effect.flatMap(spawned(['ctest', '--test-dir', folder, '--show-only=json-v1'], { cwd }), decoded(Tests, `ctest --test-dir ${folder}`))], {
        concurrency: 'unbounded',
    });
    const tested = Array.dedupe(Array.getSomes(tests.tests.map(({ backtrace }) => traced(tests.backtraceGraph)(backtrace))).map(dirname));
    const manifest = variable('VCPKG_MANIFEST_DIR');
    const vcpkg = yield* Effect.transposeOption(Option.map(Option.all({ manifest, installed: variable('VCPKG_INSTALLED_DIR'), triplet: variable('VCPKG_TARGET_TRIPLET') }), (stated) => ported({ ...stated, overlays: Option.getOrElse(variable(OVERLAYS), () => '') }, cwd)));
    return { ...model, files, tested, tidy, manifest, vcpkg };
});

const commanded = ({ isGeneratorProvided, imported, backtrace, backtraceGraph }: typeof Target.Type) => isGeneratorProvided !== true && imported !== true && (backtrace === undefined || backtraceGraph.nodes[backtrace]?.command !== undefined);

const scoped = (workspaceRoot: string, { codemodel, targets }: Effect.Success<ReturnType<typeof modeled>>) => {
    const [source, built] = [located(workspaceRoot)(codemodel.paths.source), located(workspaceRoot)(codemodel.paths.build)];
    const folder = built('.');
    const [first, ...others] = codemodel.configurations;
    const read = (listed: typeof Listed.Type) => Option.filter(Option.fromUndefinedOr(targets.get(listed.jsonFile)), commanded);
    return {
        source,
        built,
        folder,
        first,
        others,
        read,
        owned: (at: string) => inside('.')(at) && !inside(folder)(at),
        ids: new Map([...first.targets, ...(first.abstractTargets ?? [])].map((listed) => [listed.id, listed] as const)),
        closures: new Map(first.targets.map((listed) => [listed.id, new Set(Option.toArray(read(listed)).flatMap(({ dependencies = [] }) => dependencies.flatMap(({ id }) => Array.fromNullishOr(id))))] as const)),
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
                        (closure) => closure.has(id ?? ''),
                    ),
            ),
    );

const referenced = (scope: Scope, index: number) => (target: typeof Target.Type) =>
    [...(target.linkLibraries ?? []), ...(target.interfaceLinkLibraries ?? []), ...(target.compileDependencies ?? []), ...(target.interfaceCompileDependencies ?? []), ...reduced(scope, target.dependencies)].flatMap(({ id, backtrace }) =>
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
        .flatMap((listed) => Option.toArray(scope.read(listed)))
        .flatMap(({ artifacts = [] }) => artifacts.map(({ path }) => scope.built(path)));

const member = (scope: Scope, tested: ReadonlySet<string>) => (project: typeof Project.Type, index: number) =>
    Option.flatten(Array.get(scope.tops, index)).pipe(
        Option.filter(({ root }) => scope.owned(root)),
        Option.map(({ root, directory }) => {
            const own = (project.targetIndexes ?? []).flatMap((at) => Array.fromNullishOr(scope.first.targets[at]));
            const abstract = (project.abstractTargetIndexes ?? []).flatMap((at) => Array.fromNullishOr(scope.first.abstractTargets?.[at]));
            const made = [...own, ...abstract].flatMap((listed) => Option.toArray(scope.read(listed)).map((target) => ({ listed, target })));
            const buildable = new Set(made.filter(({ listed }) => own.includes(listed)).map(({ listed }) => listed.id));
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
                targets: Array.dedupe(own.filter(({ id }) => buildable.has(id)).map(Struct.get('name'))),
                languages: Array.dedupe(made.flatMap(({ target }) => (target.compileGroups ?? []).map(Struct.get('language')))),
                hasAbstractTargets: made.some(({ listed }) => abstract.includes(listed)),
                artifacts: Array.dedupe(produced(scope, buildable)),
                install: project.directoryIndexes.some((at) => scope.first.directories[at]?.hasInstallRule === true),
                tested: project.directoryIndexes.some((at) => Option.exists(Array.get(scope.first.directories, at), (folder) => tested.has(scope.source(folder.source)) || tested.has(scope.built(folder.build)))),
                inputs: Array.dedupe([...made.flatMap(({ target }) => [...sourced(scope, target.sources), ...sourced(scope, target.interfaceSources), ...target.backtraceGraph.files.map(scope.source)]), ...linked.flatMap(({ found }) => sourced(scope, found.interfaceSources))]).filter(
                    (file) => scope.owned(file) && !inside(root)(file),
                ),
                links: Array.dedupeWith(routes, (left, right) => left.root === right.root).filter((link) => link.root !== root && scope.owned(link.root)),
            };
        }),
    );

const targeted = Effect.fnUntraced(function* (workspaceRoot: string, folder: string, root: string) {
    const { reply, kinds } = yield* answered(folder);
    const scope = scoped(workspaceRoot, yield* modeled(reply, kinds));
    return yield* Array.findFirst(scope.first.projects, (project, index) => Option.filter(member(scope, new Set())(project, index), (found) => found.root === root && Array.isReadonlyArrayNonEmpty(found.targets))).pipe(
        Option.map(Struct.get('targets')),
        Effect.fromOption,
        Effect.mapError((cause) => new Cause.UnknownError(cause, `${folder} holds no target of ${root}, as its configure adds none`)),
    );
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

const called = (text: string) => {
    const read = tokens(text);
    return Option.map(
        Array.findFirst(read, ({ head }) => head === 'project'),
        ({ call }) => read.filter((token) => token.call === call).flatMap(({ argument }) => Array.fromNullishOr(argument)),
    );
};

const findVersion = (text: string, at: string) =>
    called(text).pipe(
        Option.flatMap((args) => Array.findFirst(args, ({ value }, index) => (value === 'VERSION' ? Array.get(args, index + 1) : Option.none()))),
        Effect.fromOption,
        Effect.mapError((cause) => new Cause.UnknownError(cause, `${at} states no VERSION in a project() call, which nx release reads and writes`)),
    );

const writeVersion = Effect.fnUntraced(function* (text: string, version: string, at: string) {
    yield* Effect.fromResult(SemVer.parse(version)).pipe(
        Effect.filterOrFail((parsed) => !(SemVer.isPrerelease(parsed) || SemVer.hasBuild(parsed))),
        Effect.mapError((cause) => new Cause.UnknownError(cause, `${at} takes a major.minor.patch version alone in project(VERSION), which ${version} is not`)),
    );
    const { start, end } = yield* findVersion(text, at);
    return `${text.slice(0, start)}${version}${text.slice(end)}`;
});

const configured = Effect.fnUntraced(function* (workspaceRoot: string, plan: { readonly name: string; readonly configure: string; readonly build?: string | undefined; readonly test?: string | undefined; readonly package?: string | undefined }, reading: Reading) {
    const fs = yield* FileSystem.FileSystem;
    const scope = scoped(workspaceRoot, reading);
    const members = Array.getSomes(scope.first.projects.map(member(scope, new Set(plan.test === undefined ? [] : reading.tested.map((at) => located(workspaceRoot)(at)('.'))))));
    const packed = new Set(yield* Effect.filter(members.map(Struct.get('directory')), (directory) => fs.exists(join(workspaceRoot, directory, 'CPackConfig.cmake')), { concurrency: 'unbounded' }));
    const versioned = new Set(
        yield* Effect.filter(members.filter(({ directory }) => packed.has(directory)).map(Struct.get('root')), (root) => Effect.flatMap(fs.readFileString(join(workspaceRoot, root, MANIFEST)), (text) => Effect.isSuccess(findVersion(text, posix.join(root, MANIFEST)))), { concurrency: 'unbounded' }),
    );
    const inputs = Array.dedupe(reading.files.inputs.filter(({ isGenerated, isCMake }) => isGenerated !== true && isCMake !== true).map(({ path }) => scope.source(path))).filter(scope.owned);
    const globs = Array.dedupe(
        (reading.files.globsDependent ?? [])
            .filter(({ relative: base, paths }) => Array.isReadonlyArrayEmpty(paths) || paths.some((path) => inputs.includes(scope.source(join(...Array.fromNullishOr(base), path)))))
            .map(({ expression, recurse }) => scope.source(recurse === true ? join(dirname(expression), '**', basename(expression)) : expression)),
    ).filter(scope.owned);
    const ports = Option.toArray(reading.vcpkg).flatMap(({ installed, ports: listed }) =>
        listed.map(({ name, root, artifacts }) => ({
            name,
            root: scope.source(root),
            directory: scope.source(installed),
            targets: Array.empty<string>(),
            languages: Array.empty<string>(),
            hasAbstractTargets: false,
            artifacts: artifacts.map(scope.source),
            install: false,
            tested: false,
            inputs: Array.empty<string>(),
            links: Array.empty<{ readonly root: string; readonly file: string | undefined }>(),
            packed: false,
            versioned: false,
        })),
    );
    return {
        ...plan,
        folder: scope.folder,
        tidy: reading.tidy,
        inputs,
        globs,
        manifest: Option.getOrUndefined(
            Option.filter(
                Option.map(reading.manifest, (folder) => scope.source(join(folder, REGISTRY.manifest))),
                (at) => inputs.includes(at),
            ),
        ),
        members: [...members.map((listed) => ({ ...listed, packed: packed.has(listed.directory), versioned: versioned.has(listed.root) })), ...ports.filter(({ root }) => scope.owned(root))],
    };
});

const evaluated = Effect.fnUntraced(function* (workspaceRoot: string, file: string) {
    const fs = yield* FileSystem.FileSystem;
    const tree = posix.dirname(file);
    const cwd = join(workspaceRoot, tree);
    const [user, manifest] = [posix.join(tree, 'CMakeUserPresets.json'), posix.join(tree, MANIFEST)];
    const [project, local] = yield* Effect.all([included(workspaceRoot, tree, file), Effect.flatMap(fs.exists(join(workspaceRoot, user)), (exists) => (exists ? included(workspaceRoot, tree, user) : Effect.succeed([])))], { concurrency: 'unbounded' });
    const read = Array.dedupeWith([...project, ...local], (left, right) => left.file === right.file);
    const tracked = project.map(Struct.get('file'));
    const shown = new Map((yield* spawned(['cmake', '--list-presets=all'], { cwd })).matchAll(SECTION).map(({ groups }) => [groups?.['kind'], new Set(groups?.['names']?.matchAll(LISTED).flatMap(({ groups: listed }) => Array.fromNullishOr(listed?.['name'])))] as const));
    const named = (kind: 'build' | 'test' | 'package', configurePreset: string) => {
        const stated = read.flatMap(({ presets }) => presets[kind] ?? []);
        const byName = new Map(stated.map((preset) => [preset.name, preset] as const));
        const configureOf = (preset: typeof Preset.Type): Option.Option<string> => Option.orElse(Option.fromUndefinedOr(preset.configurePreset), () => Array.findFirst(Array.ensure(preset.inherits ?? []), (parent) => Option.flatMap(Option.fromUndefinedOr(byName.get(parent)), configureOf)));
        return Option.getOrUndefined(Array.findFirst(stated, (preset) => (shown.get(kind)?.has(preset.name) === true && Option.contains(configureOf(preset), configurePreset) ? Option.some(preset.name) : Option.none())));
    };
    const workflows = read.flatMap(({ presets }) => presets.workflow ?? []);
    const planned = Array.isReadonlyArrayNonEmpty(workflows)
        ? workflows
              .filter(({ name }) => shown.get('workflow')?.has(name) === true)
              .map(({ name, steps }) => {
                  const step = (type: (typeof steps)[number]['type']) => steps.find((each) => each.type === type)?.name;
                  const configurePreset = Array.headNonEmpty(steps).name;
                  return { name, configure: configurePreset, build: step('build'), test: step('test'), package: step('package') ?? named('package', configurePreset) };
              })
        : [...(shown.get('configure') ?? [])].map((name) => ({ name, configure: name, build: named('build', name), test: named('test', name), package: named('package', name) }));
    const configures = Array.dedupe(planned.map(Struct.get('configure')));
    const found = yield* Effect.filterMapEffect(configures, (preset) => Effect.map(held(workspaceRoot, tree, preset), Result.fromOption(Function.constVoid)), { concurrency: 'unbounded' });
    const readings = yield* Effect.forEach(found, (index) => Effect.map(replied(index, cwd), (reading) => ({ preset: index.preset, failed: index.failed, reading })), { concurrency: 'unbounded' });
    const configurations = yield* Effect.filterMapEffect(planned, (plan) =>
        Option.match(
            Array.findFirst(readings, ({ preset }) => preset === plan.configure),
            {
                onNone: () => Effect.succeed(Result.failVoid),
                onSome: ({ reading }) => Effect.map(configured(workspaceRoot, plan, reading), Result.succeed),
            },
        ),
    );
    const presets = read.map(Struct.get('file'));
    const roots = new Map([tree, ...configurations.flatMap(({ members }) => members.map(Struct.get('root')))].map((at) => [at, at] as const));
    const top = Option.flatMap(called(yield* fs.readFileString(join(workspaceRoot, manifest))), Array.head);
    return {
        tree,
        name: Option.getOrUndefined(
            Option.map(
                Option.filter(top, ({ value }) => !REFERENCE.test(value)),
                Struct.get('value'),
            ),
        ),
        presets,
        planned,
        configures,
        warnings: [
            ...Array.match(Array.difference(configures, found.map(Struct.get('preset'))), {
                onEmpty: () => [],
                onNonEmpty: (unread) => [`${file} lists no projects of configure presets ${unread.join(', ')}, as no tree a configure recorded for them holds a File API reply; nx run-many -t typegen--cmake configures them`],
            }),
            ...readings.flatMap(({ preset, failed, reading }) =>
                Option.toArray(
                    Option.map(failed, (error) => `${file} preset ${preset} keeps the projects of its last successful configure, as the configure writing ${error} failed; nx run ${Array.headNonEmpty(reading.codemodel.configurations).projects[0]?.name ?? tree}:typegen--cmake configures it again and prints the failure`),
                ),
            ),
        ],
        sources: Array.dedupe([...tracked, manifest, ...configurations.flatMap(({ members }) => members.filter(Struct.get('packed')).map(({ root }) => posix.join(root, MANIFEST)))]),
        installed: Array.difference(Array.dedupe([user, ...local.map(Struct.get('file'))]), tracked).map((at) => join(workspaceRoot, at)),
        variables: Array.dedupe([...read.flatMap(({ text }) => [...text.matchAll(ENVIRONMENT)].flatMap(({ groups }) => Array.fromNullishOr(groups?.['name']))), ...(readings.some(({ reading }) => Option.isSome(reading.vcpkg)) ? [OVERLAYS] : [])]),
        configurations: configurations.map((configuration) => ({ ...configuration, shared: configuration.inputs.filter((input) => (findProjectForPath(input, roots) ?? tree) === tree), owner: configuration.manifest === undefined ? undefined : findProjectForPath(configuration.manifest, roots) })),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Configuration, configure, type Entry, evaluated, findVersion, flag, launched, MANIFEST, type Member, PRESETS, REGISTRY, targeted, watched, writeVersion };
