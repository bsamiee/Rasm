import { type as system } from 'node:os';
import { basename, delimiter, dirname, join, posix, relative, resolve } from 'node:path';
import { env } from 'node:process';
import { DependencyType, normalizePath, type RawProjectGraphDependency } from '@nx/devkit';
import { findProjectForPath } from '@nx/devkit/internal';
import { inside } from '@rasm/nx/files';
import { spawned } from '@rasm/nx/runtime';
import { Array, Cause, Effect, FileSystem, Option, Record, Schema, SemVer, String, Struct } from 'effect';
import { Backtraced, decode, load, readReply } from '#/file-api';

// --- [TYPES] ---------------------------------------------------------------------------

type Entry = Effect.Success<ReturnType<typeof evaluate>>;
type Configuration = Entry['configurations'][number];
type Member = Configuration['members'][number];

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'CMakeLists.txt';
const OVERLAYS = 'VCPKG_OVERLAY_PORTS';
const SECTION = /^Available (?<kind>\w+) presets:$(?<names>(?:\s+^ {2}.+$)+)/gmu;
const LISTED = /^ {2}"(?<name>.+?)"(?: +- .*)?$/gmu;
const MACRO = /\$(?<namespace>penv)?\{(?<name>\w+)\}/gu;
const ENVIRONMENT = /\$p?env\{(?<name>\w+)\}/gu;
const REFERENCE = /\$(?:ENV|CACHE)?\{/u;
const TOKEN = /#\[(?<comment>=*)\[[\s\S]*?\]\k<comment>\]|#[^\n]*|\[(?<bracket>=*)\[[\s\S]*?\]\k<bracket>\]|"(?<quoted>(?:\\[\s\S]|[^"\\])*)"|(?<head>[A-Za-z_]\w*)[ \t]*\(|[^\s()#"]+|[()]/gu;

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
const Tests = Schema.fromJsonString(Schema.Struct({ backtraceGraph: Backtraced, tests: Schema.Array(Schema.Struct({ backtrace: Schema.optionalKey(Schema.Int) })) }));
const Overlays = Schema.Struct({ 'overlay-ports': Schema.String.pipe(Schema.Array, Schema.optionalKey) });
const Registries = Schema.fromJsonString(Schema.Struct({ ...Overlays.fields, configuration: Schema.optionalKey(Overlays) }));
const Port = Schema.fromJsonString(Schema.Struct({ name: Schema.String }));
const Installed = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Struct({ package_name: Schema.String, triplet: Schema.String })));
const Owned = Schema.fromJsonString(Schema.Struct({ results: Schema.Record(Schema.String, Schema.Struct({ owns: Schema.Array(Schema.String) })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const include = (workspaceRoot: string, tree: string, file: string): Effect.Effect<readonly { readonly file: string; readonly text: string; readonly presets: typeof Presets.Type }[], Error, FileSystem.FileSystem> =>
    Effect.gen(function* () {
        const text = yield* FileSystem.FileSystem.use((fs) => fs.readFileString(join(workspaceRoot, file)));
        const presets = yield* decode(Presets, file)(text);
        const [source, folder] = [join(workspaceRoot, tree), join(workspaceRoot, posix.dirname(file))];
        const macros: Readonly<Record<string, string>> = { sourceDir: source, sourceParentDir: dirname(source), sourceDirName: basename(source), fileDir: folder, hostSystemName: system().replace(/^Windows_NT$/u, 'Windows'), pathListSep: delimiter, dollar: '$' };
        const named = (presets.include ?? []).map((at) => at.replaceAll(MACRO, (macro, penv: string | undefined, name: string) => (penv === undefined ? (macros[name] ?? macro) : (env[name] ?? ''))));
        const nested = yield* Effect.forEach(named, (at) => include(workspaceRoot, tree, normalizePath(relative(workspaceRoot, resolve(folder, at)))));
        return [{ file, text, presets }, ...nested.flat()];
    });

const loadStated = <S extends Schema.Decoder<unknown>>(schema: S, file: string) =>
    load(schema, file).pipe(
        Effect.asSome,
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
    );

const findPorts = Effect.fnUntraced(function* ({ manifest, installed, triplet, overlays }: { readonly manifest: string; readonly installed: string; readonly triplet: string; readonly overlays: Option.Option<string> }, cwd: string) {
    const list = <S extends Schema.Decoder<unknown>>(schema: S, command: string, words: readonly string[]) => Effect.flatMap(spawned(['vcpkg', command, '--x-json', '--x-wait-for-lock', `--x-install-root=${installed}`, ...words], { cwd }), decode(schema, `vcpkg ${command} --x-install-root=${installed}`));
    const registries = yield* Effect.forEach(['vcpkg.json', 'vcpkg-configuration.json'], (file) => loadStated(Registries, join(manifest, file)), { concurrency: 'unbounded' });
    const searched = [
        ...[...Option.toArray(overlays).flatMap(String.split(';')), ...(env[OVERLAYS] ?? '').split(delimiter)].filter(String.isNonEmpty).map((at) => resolve(cwd, at)),
        ...Array.getSomes(registries)
            .flatMap(({ configuration = {}, ...stated }) => [...(configuration['overlay-ports'] ?? []), ...(stated['overlay-ports'] ?? [])])
            .map((at) => resolve(manifest, at)),
    ];
    const held = searched.length === 0 ? [] : Record.values(yield* list(Installed, 'list', []));
    const candidates = Array.dedupe(held.filter((spec) => spec.triplet === triplet).map(Struct.get('package_name'))).flatMap((name) =>
        searched.flatMap((overlay) => [
            { name, root: overlay },
            { name, root: join(overlay, name) },
        ]),
    );
    const declared = yield* Effect.filter(candidates, ({ name, root }) => Effect.map(loadStated(Port, join(root, 'vcpkg.json')), (port) => Option.getOrUndefined(port)?.name === name), { concurrency: 'unbounded' });
    const found = Array.dedupeWith(declared, (left, right) => left.name === right.name);
    const { results }: typeof Owned.Type = found.length === 0 ? { results: {} } : yield* list(Owned, 'x-package-info', ['--x-installed', ...found.map(({ name }) => `${name}:${triplet}`)]);
    return found.map(({ name, root }) => ({ name, root, directory: installed, artifacts: (results[`${name}:${triplet}`]?.owns ?? []).filter((entry) => !entry.endsWith('/')).map((entry) => join(installed, entry)) }));
});

const trace = ({ nodes, files }: typeof Backtraced.Type, at: number | undefined): string | undefined => {
    const node = nodes[at ?? -1];
    return node?.parent === undefined ? files[node?.file ?? -1] : trace({ nodes, files }, node.parent);
};

const findCall = (text: string) => {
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
    return Option.map(
        Array.findFirst(read, ({ head }) => head === 'project'),
        ({ call }) => read.filter((token) => token.call === call).flatMap(({ argument }) => Array.fromNullishOr(argument)),
    );
};

const findVersion = (text: string, at: string) =>
    findCall(text).pipe(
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

const readTree = Effect.fnUntraced(function* (workspaceRoot: string, tree: string, preset: string) {
    const { folder, failed, projects, targets, files, source, built, variable, tidy } = yield* readReply(workspaceRoot, tree, preset);
    const cwd = join(workspaceRoot, tree);
    const owned = (at: string) => inside('.')(at) && !inside(built('.'))(at);
    const manifest = variable('VCPKG_MANIFEST_DIR');
    const stated = Option.all({ manifest, installed: variable('VCPKG_INSTALLED_DIR'), triplet: variable('VCPKG_TARGET_TRIPLET') });
    const [{ backtraceGraph, tests }, vcpkg] = yield* Effect.all([Effect.flatMap(spawned(['ctest', '--test-dir', folder, '--show-only=json-v1'], { cwd }), decode(Tests, `ctest --test-dir ${folder}`)), Effect.transposeOption(Option.map(stated, (at) => findPorts({ ...at, overlays: variable(OVERLAYS) }, cwd)))], {
        concurrency: 'unbounded',
    });
    const tested = new Set(tests.flatMap(({ backtrace }) => Array.fromNullishOr(trace(backtraceGraph, backtrace))).map((file) => source(dirname(file))));
    const byId = new Map(targets.map((target) => [target.id, target] as const));
    const linked = targets.flatMap(({ root, backtraceGraph: traced, linkLibraries = [], interfaceLinkLibraries = [], compileDependencies = [], interfaceCompileDependencies = [], dependencies = [] }) => {
        const transitive = new Set(dependencies.flatMap(({ id = '' }) => byId.get(id)?.dependencies ?? []).map(Struct.get('id')));
        const direct = dependencies.filter(({ id }) => !transitive.has(id));
        return [...linkLibraries, ...interfaceLinkLibraries, ...compileDependencies, ...interfaceCompileDependencies, ...direct].map(({ id = '', backtrace }) => ({ from: root, other: byId.get(id), at: trace(traced, backtrace) }));
    });
    const edges = linked.flatMap(({ from, other, at }): readonly RawProjectGraphDependency[] => {
        const ends = { source: from, target: other?.root ?? from };
        const sourceFile = Array.fromNullishOr(at).map(source).find(owned);
        return ends.source === ends.target || ![ends.source, ends.target].every(owned) ? [] : [sourceFile === undefined ? { ...ends, type: DependencyType.implicit } : { ...ends, type: DependencyType.static, sourceFile }];
    });
    const members = yield* Effect.forEach(
        projects.filter(({ root }) => owned(root)),
        Effect.fnUntraced(function* ({ name, root, directory, directories }) {
            const fs = yield* FileSystem.FileSystem;
            const own = targets.filter((target) => target.root === root);
            const buildable = own.filter(({ abstract }) => abstract !== true);
            const links = linked.filter(({ from }) => from === root);
            const sources = [...own.flatMap(({ sources: compiled = [], interfaceSources = [] }) => [...compiled, ...interfaceSources]), ...links.flatMap(({ other }) => other?.interfaceSources ?? [])].filter(({ isGenerated }) => isGenerated !== true).map(({ path }) => path);
            const at = posix.join(root, MANIFEST);
            const packed = yield* fs.exists(join(workspaceRoot, directory, 'CPackConfig.cmake'));
            return {
                name,
                root,
                directory,
                targets: Array.dedupe(buildable.map(Struct.get('name'))),
                languages: Array.dedupe(own.flatMap(({ compileGroups = [] }) => compileGroups.map(Struct.get('language')))),
                hasAbstractTargets: own.length > buildable.length,
                artifacts: Array.dedupe(buildable.flatMap(({ artifacts = [] }) => artifacts).map(({ path }) => built(path))),
                install: directories.some(Struct.get('install')),
                tested: directories.some((each) => tested.has(each.root) || tested.has(each.directory)),
                inputs: Array.dedupe([...sources, ...own.flatMap((target) => target.backtraceGraph.files)].map(source)).filter((file) => owned(file) && !inside(root)(file)),
                packed,
                versioned: packed && (yield* Effect.flatMap(fs.readFileString(join(workspaceRoot, at)), (text) => Effect.isSuccess(findVersion(text, at)))),
            };
        }),
        { concurrency: 'unbounded' },
    );
    const inputs = Array.dedupe(files.inputs.filter(({ isGenerated, isCMake }) => isGenerated !== true && isCMake !== true).map(({ path }) => source(path))).filter(owned);
    const globs = (files.globsDependent ?? [])
        .filter(({ relative: base, paths }) => Array.isReadonlyArrayEmpty(paths) || paths.some((path) => inputs.includes(source(join(...Array.fromNullishOr(base), path)))))
        .map(({ expression, recurse }) => source(recurse === true ? join(dirname(expression), '**', basename(expression)) : expression));
    const ports = Option.getOrElse(vcpkg, () => []).map(({ name, root, directory, artifacts }) => ({
        name,
        root: source(root),
        directory: source(directory),
        targets: [],
        languages: [],
        hasAbstractTargets: false,
        artifacts: artifacts.map(source),
        install: false,
        tested: false,
        inputs: [],
        packed: false,
        versioned: false,
    }));
    return {
        preset,
        failed,
        name: projects[0]?.name ?? tree,
        variables: Option.isSome(vcpkg) ? [OVERLAYS] : [],
        folder: built('.'),
        tidy,
        inputs,
        globs: Array.dedupe(globs).filter(owned),
        manifest: Option.toArray(manifest)
            .map((at) => source(join(at, 'vcpkg.json')))
            .find((at) => inputs.includes(at)),
        members: [...members, ...ports.filter(({ root }) => owned(root))],
        edges,
    };
});

const evaluate = Effect.fnUntraced(function* (workspaceRoot: string, file: string) {
    const fs = yield* FileSystem.FileSystem;
    const tree = posix.dirname(file);
    const cwd = join(workspaceRoot, tree);
    const [user, manifest] = [posix.join(tree, 'CMakeUserPresets.json'), posix.join(tree, MANIFEST)];
    const [project, local] = yield* Effect.all([include(workspaceRoot, tree, file), Effect.flatMap(fs.exists(join(workspaceRoot, user)), (exists) => (exists ? include(workspaceRoot, tree, user) : Effect.succeed([])))], { concurrency: 'unbounded' });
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
    const answered = yield* Effect.forEach(configures, (preset) => Effect.catchNoSuchElement(readTree(workspaceRoot, tree, preset)), { concurrency: 'unbounded' });
    const readings = Array.getSomes(answered);
    const presets = read.map(Struct.get('file'));
    const listed = readings.flatMap(Struct.get('members'));
    const roots = new Map([tree, ...listed.map(Struct.get('root'))].map((at) => [at, at] as const));
    const top = Option.flatMap(findCall(yield* fs.readFileString(join(workspaceRoot, manifest))), Array.head);
    return {
        tree,
        roots: [...roots.keys()],
        name: Option.getOrUndefined(Option.filter(top, ({ value }) => !REFERENCE.test(value)))?.value,
        presets,
        planned,
        configures,
        warnings: [
            ...Array.match(Array.difference(configures, readings.map(Struct.get('preset'))), {
                onEmpty: () => [],
                onNonEmpty: (unread) => [`${file} lists no projects of configure presets ${unread.join(', ')}, as no tree a configure recorded for them holds a File API reply; nx run-many -t typegen--cmake configures them`],
            }),
            ...readings.flatMap(({ preset, name, failed }) => Array.fromNullishOr(failed).map((error) => `${file} preset ${preset} keeps the projects of its last successful configure, as the configure writing ${error} failed; nx run ${name}:typegen--cmake configures it again and prints the failure`)),
        ],
        sources: Array.dedupe([...tracked, manifest, ...listed.filter(Struct.get('packed')).map(({ root }) => posix.join(root, MANIFEST))]),
        installed: Array.difference(Array.dedupe([user, ...local.map(Struct.get('file'))]), tracked).map((at) => join(workspaceRoot, at)),
        variables: Array.dedupe([...read.flatMap(({ text }) => [...text.matchAll(ENVIRONMENT)].flatMap(({ groups }) => Array.fromNullishOr(groups?.['name']))), ...readings.flatMap(Struct.get('variables'))]),
        edges: Array.dedupeWith(readings.flatMap(Struct.get('edges')), (left, right) => left.source === right.source && left.target === right.target),
        configurations: planned.flatMap((plan) => {
            const reading = readings.find(({ preset }) => preset === plan.configure);
            const owner = reading?.manifest === undefined ? undefined : findProjectForPath(reading.manifest, roots);
            const shared = (reading?.inputs ?? []).filter((input) => (findProjectForPath(input, roots) ?? tree) === tree);
            const members = (reading?.members ?? []).map((member) => ({ ...member, tested: member.tested && plan.test !== undefined }));
            return Array.fromNullishOr(reading).map(({ folder, tidy, inputs, globs, manifest: registry }) => ({ ...plan, folder, tidy, inputs, globs, manifest: registry, owner, shared, members }));
        }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Configuration, type Entry, evaluate, findVersion, MANIFEST, type Member, writeVersion };
