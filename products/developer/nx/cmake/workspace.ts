import { type as system } from 'node:os';
import { basename, delimiter, dirname, join, posix, relative, resolve } from 'node:path';
import { env } from 'node:process';
import { DependencyType, escapeGlob, normalizePath, type RawProjectGraphDependency } from '@nx/devkit';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { spawn } from '@rasm/nx/runtime';
import { Array, Cause, Effect, FileSystem, Option, type PlatformError, Record, Schema, String, Struct } from 'effect';
import { toProjectName } from 'nx/src/config/to-project-name';
import { isContainedRelativePath } from 'nx/src/utils/path';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import { BacktraceGraph, decode, readReply } from '#/file-api';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'CMakeLists.txt';
const OVERLAYS = 'VCPKG_OVERLAY_PORTS';
const MACRO = /\$(?<namespace>penv)?\{(?<name>\w+)\}/gu;
const TOKEN = /#\[(?<comment>=*)\[[\s\S]*?\]\k<comment>\]|#[^\n]*|\[(?<bracket>=*)\[[\s\S]*?\]\k<bracket>\]|"(?<quoted>(?:\\[\s\S]|[^"\\])*)"|[^\s()#"]+|[()]/dgu;

// --- [MODELS] --------------------------------------------------------------------------

const Preset = Schema.Struct({ name: Schema.String, configurePreset: Schema.optionalKey(Schema.String), inherits: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.String)])) });
const Presets = Schema.fromJsonString(
    Schema.Struct({
        include: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        ...Struct.Record(['configurePresets', 'buildPresets', 'testPresets', 'packagePresets'], Preset.pipe(Schema.Array, Schema.optionalKey)),
        workflowPresets: Schema.Struct({ name: Schema.String, steps: Schema.NonEmptyArray(Schema.Struct({ type: Schema.Literals(['configure', 'build', 'test', 'package']), name: Schema.String })) }).pipe(Schema.Array, Schema.optionalKey),
    }),
);
const Tests = Schema.fromJsonString(Schema.Struct({ backtraceGraph: BacktraceGraph, tests: Schema.Array(Schema.Struct({ backtrace: Schema.optionalKey(Schema.Int) })) }));
const Overlays = Schema.Struct({ 'overlay-ports': Schema.String.pipe(Schema.Array, Schema.optionalKey) });
const Registries = Schema.fromJsonString(Schema.Struct({ ...Overlays.fields, ...Struct.Record(['configuration', 'vcpkg-configuration'], Schema.optionalKey(Overlays)) }));
const Port = Schema.fromJsonString(Schema.Struct({ name: Schema.String }));
const InstalledPorts = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Struct({ package_name: Schema.String, triplet: Schema.String })));
const PortFiles = Schema.fromJsonString(Schema.Struct({ results: Schema.Record(Schema.String, Schema.Struct({ owns: Schema.Array(Schema.String) })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const include = (workspaceRoot: string, tree: string, file: string): Effect.Effect<readonly { readonly file: string; readonly text: string; readonly presets: typeof Presets.Type }[], PlatformError.PlatformError | Cause.UnknownError, FileSystem.FileSystem> =>
    Effect.gen(function* () {
        const text = yield* FileSystem.FileSystem.use((fs) => fs.readFileString(join(workspaceRoot, file)));
        const presets = yield* decode(Presets, file)(text);
        const [source, folder] = [join(workspaceRoot, tree), join(workspaceRoot, posix.dirname(file))];
        const macros: Readonly<Record<string, string>> = { sourceDir: source, sourceParentDir: dirname(source), sourceDirName: basename(source), fileDir: folder, hostSystemName: system().replace(/^Windows_NT$/u, 'Windows'), pathListSep: delimiter, dollar: '$' };
        const named = (presets.include ?? []).map((at) => at.replaceAll(MACRO, (macro, penv: string | undefined, name: string) => (penv === undefined ? (macros[name] ?? macro) : (env[name] ?? ''))));
        const nested = yield* Effect.forEach(named, (at) => include(workspaceRoot, tree, normalizePath(relative(workspaceRoot, resolve(folder, at)))));
        return [{ file, text, presets }, ...nested.flat()];
    });

const findPorts = Effect.fnUntraced(function* ({ manifest, installed, triplet, overlays }: { readonly manifest: string; readonly installed: string; readonly triplet: string; readonly overlays: Option.Option<string> }, cwd: string) {
    const fs = yield* FileSystem.FileSystem;
    const readOptional = <S extends Schema.Decoder<unknown>>(schema: S, file: string) =>
        fs.readFileString(file).pipe(
            Effect.flatMap(decode(schema, file)),
            Effect.asSome,
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        );
    const list = <S extends Schema.Decoder<unknown>>(schema: S, command: string, words: readonly string[]) => Effect.flatMap(spawn(['vcpkg', command, '--x-json', '--x-wait-for-lock', `--x-install-root=${installed}`, ...words], { cwd }), decode(schema, `vcpkg ${command} --x-install-root=${installed}`));
    const registries = yield* Effect.forEach(['vcpkg.json', 'vcpkg-configuration.json'], (file) => readOptional(Registries, join(manifest, file)), { concurrency: 'unbounded' });
    const searched = [
        ...[...Option.toArray(overlays).flatMap(String.split(';')), ...(env[OVERLAYS] ?? '').split(delimiter)].filter(String.isNonEmpty).map((at) => resolve(cwd, at)),
        ...Array.getSomes(registries)
            .flatMap((stated) => [stated.configuration, stated['vcpkg-configuration'], stated].flatMap((held) => held?.['overlay-ports'] ?? []))
            .map((at) => resolve(manifest, at)),
    ];
    const held = searched.length === 0 ? [] : Record.values(yield* list(InstalledPorts, 'list', []));
    const names = Array.dedupe(held.filter((spec) => spec.triplet === triplet).map(Struct.get('package_name')));
    const candidates = Array.cartesian(names, searched).flatMap(([name, overlay]) => [overlay, join(overlay, name)].map((root) => ({ name, root })));
    const declared = yield* Effect.filter(candidates, ({ name, root }) => Effect.map(readOptional(Port, join(root, 'vcpkg.json')), (port) => Option.getOrUndefined(port)?.name === name), { concurrency: 'unbounded' });
    const found = Array.dedupeWith(declared, (left, right) => left.name === right.name);
    const { results }: typeof PortFiles.Type = found.length === 0 ? { results: {} } : yield* list(PortFiles, 'x-package-info', ['--x-installed', ...found.map(({ name }) => `${name}:${triplet}`)]);
    return found.map(({ name, root }) => ({ name, root, directory: installed, artifacts: (results[`${name}:${triplet}`]?.owns ?? []).filter((entry) => !entry.endsWith('/')).map((entry) => join(installed, entry)) }));
});

const findListFile = ({ nodes, files }: typeof BacktraceGraph.Type, at: number | undefined) => {
    const frames = Array.unfold(at, (index) => Option.map(Option.fromUndefinedOr(nodes[index ?? -1]), ({ file, parent }) => [file, parent] as const));
    return frames.slice(-1).flatMap((file) => Array.fromNullishOr(files[file]));
};

const parseProject = (text: string) => {
    const [, tokens] = Array.mapAccum(
        text.matchAll(TOKEN).filter(([token]) => !token.startsWith('#')),
        0,
        (outer, { 0: token, index, indices }) => {
            const depth = outer + Number(token === '(') - Number(token === ')');
            const [start, end] = indices?.groups?.['quoted'] ?? [index, index + token.length];
            return [depth, { depth, start, end, value: text.slice(start, end) }] as const;
        },
    );
    const called = Array.dropWhile(tokens, ({ depth, value }) => depth > 0 || value.toLowerCase() !== 'project');
    return Array.takeWhile(called.slice(2), ({ depth }) => depth > 0);
};

const findVersion = (text: string, at: string) => {
    const [, version] = Array.dropWhile(parseProject(text), ({ value }) => value !== 'VERSION');
    return Effect.mapError(Effect.fromNullishOr(version), (cause) => new Cause.UnknownError(cause, `${at}: no VERSION in a project() call`));
};

const readTree = Effect.fnUntraced(function* (workspaceRoot: string, tree: string, preset: string) {
    const { folder, failed, projects, targets, files, source, built, variable, tidy } = yield* readReply(workspaceRoot, tree, preset);
    const fs = yield* FileSystem.FileSystem;
    const cwd = join(workspaceRoot, tree);
    const stated = Option.all({ manifest: variable('VCPKG_MANIFEST_DIR'), installed: variable('VCPKG_INSTALLED_DIR'), triplet: variable('VCPKG_TARGET_TRIPLET') });
    const listed = Effect.flatMap(spawn(['ctest', '--test-dir', folder, '--show-only=json-v1'], { cwd }), decode(Tests, `ctest --test-dir ${folder}`));
    const ported = Option.map(stated, (at) => findPorts({ ...at, overlays: variable(OVERLAYS) }, cwd)).pipe(Effect.transposeOption);
    const [{ backtraceGraph, tests }, ports] = yield* Effect.all([listed, ported], { concurrency: 'unbounded' });
    const rooted = [
        ...projects.map((project) => ({ ...project, manifest: posix.join(project.root, MANIFEST), artifacts: Array.empty<string>() })),
        ...Option.getOrElse(ports, Array.empty).map(({ name, root, directory, artifacts }) => ({ name, root: source(root), directory: source(directory), manifest: posix.join(source(root), 'vcpkg.json'), install: false, directories: [], artifacts: artifacts.map(source) })),
    ];
    const sources = [...files.inputs, ...targets.flatMap(({ sources: compiled = [], interfaceSources = [] }) => [...compiled, ...interfaceSources])].map(({ path }) => source(path));
    const candidates = Array.dedupe([...rooted.map(Struct.get('manifest')), ...sources]).map(escapeGlob);
    const held = new Set(yield* Effect.promise(() => globWithWorkspaceContext(workspaceRoot, candidates, [posix.join(escapeGlob(built('.')), '**')])));
    const kept = rooted.filter((member) => held.has(member.manifest));
    const roots = new Set(kept.map(Struct.get('root')));
    const tested = new Set(tests.flatMap(({ backtrace }) => findListFile(backtraceGraph, backtrace)).map((file) => source(dirname(file))));
    const byId = new Map(targets.map((target) => [target.id, target] as const));
    const linked = targets.flatMap(({ root, backtraceGraph: graph, linkLibraries = [], interfaceLinkLibraries = [], compileDependencies = [], interfaceCompileDependencies = [], objectDependencies = [], orderDependencies = [], dependencies = [] }) => {
        const transitive = new Set(dependencies.flatMap(({ id = '' }) => byId.get(id)?.dependencies ?? []).map(Struct.get('id')));
        const direct = dependencies.filter(({ id }) => !transitive.has(id));
        return [...linkLibraries, ...interfaceLinkLibraries, ...compileDependencies, ...interfaceCompileDependencies, ...objectDependencies, ...orderDependencies, ...direct].map(({ id = '', backtrace }) => ({ from: root, other: byId.get(id), at: findListFile(graph, backtrace).map(source) }));
    });
    const edges = linked.flatMap(({ from, other, at }): readonly RawProjectGraphDependency[] => {
        const ends = { source: from, target: other?.root ?? from };
        const sourceFile = at.find((file) => held.has(file));
        return ends.source === ends.target || ![ends.source, ends.target].every((root) => roots.has(root)) ? [] : [sourceFile === undefined ? { ...ends, type: DependencyType.implicit } : { ...ends, type: DependencyType.static, sourceFile }];
    });
    const members = yield* Effect.forEach(
        kept,
        Effect.fnUntraced(function* ({ name, root, directory, install, directories, artifacts: installed, manifest: at }) {
            const own = targets.filter((target) => target.root === root);
            const buildable = own.filter(({ abstract }) => abstract !== true);
            const compiled = [...own.flatMap((target) => [...(target.sources ?? []), ...(target.interfaceSources ?? [])]), ...linked.filter(({ from }) => from === root).flatMap(({ other }) => other?.interfaceSources ?? [])].filter(({ isGenerated }) => isGenerated !== true).map(({ path }) => path);
            const packed = yield* fs.exists(join(workspaceRoot, directory, 'CPackConfig.cmake'));
            return {
                name,
                root,
                directory,
                install,
                packed,
                versioned: packed && (yield* Effect.flatMap(fs.readFileString(join(workspaceRoot, at)), (text) => Effect.isSuccess(findVersion(text, at)))),
                targets: Array.dedupe(buildable.map(Struct.get('name'))),
                languages: Array.dedupe(own.flatMap(({ compileGroups = [] }) => compileGroups.map(Struct.get('language')))),
                hasAbstractTargets: own.length > buildable.length,
                artifacts: [...installed, ...Array.dedupe(buildable.flatMap(({ artifacts = [] }) => artifacts).map(({ path }) => built(path)))],
                tested: directories.some((each) => tested.has(each.root) || tested.has(each.directory)),
                inputs: Array.dedupe([...compiled, ...own.flatMap((target) => target.backtraceGraph.files)].map(source)).filter((file) => held.has(file) && !ancestorDirectories(file).includes(root)),
            };
        }),
        { concurrency: 'unbounded' },
    );
    const inputs = Array.dedupe(files.inputs.filter(({ isGenerated, isCMake }) => isGenerated !== true && isCMake !== true).map(({ path }) => source(path))).filter((file) => held.has(file));
    const globs = (files.globsDependent ?? [])
        .filter(({ relative: base, paths }) => Array.isReadonlyArrayEmpty(paths) || paths.some((path) => inputs.includes(source(join(...Array.fromNullishOr(base), path)))))
        .map(({ expression, recurse }) => source(recurse === true ? join(dirname(expression), '**', basename(expression)) : expression));
    const manifests = Option.toArray(stated).map(({ manifest, installed }) => ({ manifest: source(join(manifest, 'vcpkg.json')), installed: source(installed) }));
    return { preset, failed, folder: built('.'), tidy, inputs, globs: Array.dedupe(globs).filter((at) => isContainedRelativePath(at) && !ancestorDirectories(at).includes(built('.'))), vcpkg: manifests.find(({ manifest }) => inputs.includes(manifest)), members, edges };
});

const evaluate = Effect.fnUntraced(function* (workspaceRoot: string, file: string) {
    const fs = yield* FileSystem.FileSystem;
    const tree = posix.dirname(file);
    const [user, manifest] = [posix.join(tree, 'CMakeUserPresets.json'), posix.join(tree, MANIFEST)];
    const listing = yield* spawn(['cmake', '--list-presets=all'], { cwd: join(workspaceRoot, tree) });
    const shown = new Map(Array.chunksOf(listing.split(/^Available (?<kind>\w+) presets:$/mu).slice(1), 2).map(([kind, names = '']) => [kind, new Set(names.matchAll(/(?<=^ {2}").+?(?="(?: +- .*)?$)/gmu).map(([name]) => name))] as const));
    const project = yield* include(workspaceRoot, tree, file);
    const local = yield* include(workspaceRoot, tree, user).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed([])));
    const read = Array.dedupeWith([...project, ...local], (left, right) => left.file === right.file);
    const tracked = project.map(Struct.get('file'));
    const files = read.map(Struct.get('file'));
    const findPreset = (kind: 'build' | 'test' | 'package', configurePreset: string) => {
        const stated = read.flatMap(({ presets }) => presets[`${kind}Presets` as const] ?? []);
        const byName = Record.fromIterableWith(stated, (preset) => [preset.name, preset] as const);
        const configureOf = (preset: typeof Preset.Type): Option.Option<string> => Option.orElse(Option.fromUndefinedOr(preset.configurePreset), () => Array.findFirst(Array.ensure(preset.inherits ?? []), (parent) => Option.flatMap(Record.get(byName, parent), configureOf)));
        return stated.find((preset) => shown.get(kind)?.has(preset.name) === true && Option.contains(configureOf(preset), configurePreset))?.name;
    };
    const workflows = read.flatMap(({ presets }) => presets.workflowPresets ?? []);
    const planned = Array.isReadonlyArrayNonEmpty(workflows)
        ? workflows
              .filter(({ name }) => shown.get('workflow')?.has(name) === true)
              .map(({ name, steps }) => {
                  const step = (type: (typeof steps)[number]['type']) => steps.find((each) => each.type === type)?.name;
                  const configurePreset = Array.headNonEmpty(steps).name;
                  return { name, configure: configurePreset, build: step('build'), test: step('test'), package: step('package') ?? findPreset('package', configurePreset) };
              })
        : [...(shown.get('configure') ?? [])].map((name) => ({ name, configure: name, build: findPreset('build', name), test: findPreset('test', name), package: findPreset('package', name) }));
    const configures = Array.dedupe(planned.map(Struct.get('configure')));
    const declared = read.flatMap(({ presets }) => presets.configurePresets ?? []);
    const parents = Record.fromIterableWith(declared, ({ name, inherits = [] }) => [name, Array.ensure(inherits)] as const);
    const lineage = (name: string): readonly string[] => [name, ...(parents[name] ?? []).flatMap(lineage)];
    const families = Record.filter(
        Record.fromIterableWith(declared, ({ name }) => [name, configures.filter((preset) => lineage(preset).includes(name))] as const),
        Array.isReadonlyArrayNonEmpty,
    );
    const readings = Array.getSomes(yield* Effect.forEach(configures, (preset) => Effect.catchNoSuchElement(readTree(workspaceRoot, tree, preset)), { concurrency: 'unbounded' }));
    const [top] = parseProject(yield* fs.readFileString(join(workspaceRoot, manifest)));
    const unread = Array.difference(configures, readings.map(Struct.get('preset')));
    return {
        tree,
        name: top === undefined || /\$(?:ENV|CACHE)?\{/u.test(top.value) ? toProjectName(join(workspaceRoot, file)) : top.value,
        presets: files,
        planned,
        configures,
        families,
        readings,
        warnings: [
            ...(unread.length === 0 ? [] : [`${file}: no File API reply of configure presets ${unread.join(', ')}, nx run-many -t configure--cmake writes it`]),
            ...readings.flatMap(({ preset, failed }) => Array.fromNullishOr(failed).map((error) => `${file}: configure preset ${preset} failed at ${error} and keeps its earlier projects, nx run-many -t configure--cmake prints the failure`)),
        ],
        sources: Array.dedupe([...tracked, manifest, ...readings.flatMap(Struct.get('inputs'))]),
        installed: Array.difference(Array.dedupe([user, ...files]), tracked).map((at) => join(workspaceRoot, at)),
        variables: Array.dedupe([...read.flatMap(({ text }) => [...text.matchAll(/(?<=\$p?env\{)\w+(?=\})/gu)].map(([name]) => name)), OVERLAYS]),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluate, findVersion, MANIFEST };
