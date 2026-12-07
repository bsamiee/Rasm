import { basename, delimiter, dirname, join, posix, resolve } from 'node:path';
import { env } from 'node:process';
import { DependencyType, escapeGlob, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { findProjectForPath, quoteShellArg } from '@nx/devkit/internal';
import { createPlugin } from '@rasm/nx/plugin';
import { Array, Cause, Effect, FileSystem, Match, Option, type PlatformError, Predicate, Record, Schema, String, Struct } from 'effect';
import { cmakeLists } from '#/cmake-lists';
import { fileApi } from '#/file-api';

// --- [TYPES] ---------------------------------------------------------------------------

type Platform = 'darwin' | 'linux' | 'win32';

interface TreeMember {
    readonly name: string;
    readonly root: string;
    readonly directory: string;
    readonly install: boolean;
    readonly packed: boolean;
    readonly versioned: boolean;
    readonly targets: readonly string[];
    readonly languages: readonly string[];
    readonly hasAbstractTargets: boolean;
    readonly artifacts: readonly string[];
    readonly tested: boolean;
    readonly inputs: readonly string[];
}

interface TreeReading {
    readonly preset: string;
    readonly folder: string;
    readonly folderAbsolute: string;
    readonly tidy: readonly { readonly language: string; readonly launcher: string; readonly config: string | undefined; readonly fixesDir: string | undefined }[];
    readonly inputs: readonly string[];
    readonly globs: readonly string[];
    readonly vcpkg: { readonly manifest: string; readonly installed: string } | undefined;
    readonly cachePatterns: readonly string[];
    readonly members: readonly TreeMember[];
}

interface EvaluatedTree {
    readonly tree: string;
    readonly name: string;
    readonly presets: readonly string[];
    readonly planned: readonly { readonly name: string; readonly configure: string; readonly build: string | undefined; readonly test: string | undefined; readonly package: string | undefined }[];
    readonly configures: readonly string[];
    readonly families: Record.ReadonlyRecord<string, readonly string[]>;
    readonly presetPlatforms: Record.ReadonlyRecord<string, readonly Platform[] | undefined>;
    readonly readings: readonly TreeReading[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const OVERLAY_PORTS = 'VCPKG_OVERLAY_PORTS';
const OVERLAY_TRIPLETS = 'VCPKG_OVERLAY_TRIPLETS';
const SOURCES = ['default', '^default'] as const;
const HOST = [{ env: 'CMAKE_SYSTEM_ENVIRONMENT_ID' }, { runtime: 'cmake --version' }, { runtime: 'node -p process.platform+process.arch' }] as const;
const ALL_PLATFORMS: readonly Platform[] = ['darwin', 'linux', 'win32'];
const HOST_PLATFORMS: Record.ReadonlyRecord<string, Platform> = { Darwin: 'darwin', Linux: 'linux', Windows: 'win32' };
const VCPKG_CACHE_FOLDERS = [{ variable: 'VCPKG_DEFAULT_BINARY_CACHE' }, { variable: 'VCPKG_DOWNLOADS' }, { variable: 'X_VCPKG_REGISTRIES_CACHE' }] as const;
const TRIPLET_INCLUDE = /include\(\s*"?(?:\$\{CMAKE_CURRENT_LIST_DIR\}\/)?(?<file>[^"\s)]+\.cmake)"?\s*\)/gu;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct(
        Struct.Record(
            ['outputPath', 'configureTargetName', 'buildTargetName', 'checkTargetName', 'checkCppTargetName', 'checkClangTidyTargetName', 'fixTargetName', 'testTargetName', 'packTargetName', 'installTargetName', 'upgradeTargetName', 'upgradeVcpkgTargetName', 'cleanTargetName', 'attachTargetName'],
            Schema.optionalKey(Schema.NonEmptyString),
        ),
    ),
) {}

const Tests = Schema.fromJsonString(Schema.Struct({ backtraceGraph: fileApi.BacktraceGraph, tests: Schema.Array(Schema.Struct({ backtrace: Schema.optionalKey(Schema.Int) })) }));
const Overlays = Schema.Struct({ 'overlay-ports': Schema.String.pipe(Schema.Array, Schema.optionalKey), 'overlay-triplets': Schema.String.pipe(Schema.Array, Schema.optionalKey) });
const Registries = Schema.fromJsonString(Schema.Struct({ ...Overlays.fields, ...Struct.Record(['configuration', 'vcpkg-configuration'], Schema.optionalKey(Overlays)) }));
const Port = Schema.fromJsonString(Schema.Struct({ name: Schema.String }));
const InstalledPorts = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Struct({ package_name: Schema.String, triplet: Schema.String })));
class PortFilesData extends Schema.Opaque<PortFilesData>()(Schema.Struct({ results: Schema.Record(Schema.String, Schema.Struct({ owns: Schema.Array(Schema.String) })) })) {}
const PortFiles = Schema.fromJsonString(PortFilesData);

// --- [OPERATIONS] ----------------------------------------------------------------------

const locate = (base: string, at: string) => posix.relative(base, at) || '.';
const workspacePath = (at: string) => posix.join('{workspaceRoot}', at);

const hostPlatformOf = (value: unknown): Option.Option<Platform> => (Predicate.isString(value) ? Record.get(HOST_PLATFORMS, value) : Option.none());
const intersectPlatforms = (sets: readonly (readonly Platform[])[]): readonly Platform[] => sets.reduce((left, right) => left.filter((each) => right.includes(each)));

const conditionPlatforms = (condition: unknown): Option.Option<readonly Platform[]> =>
    Predicate.isObject(condition) && Predicate.isString(condition['type'])
        ? Match.value(condition['type']).pipe(
              Match.whenOr('equals', 'notEquals', (type) =>
                  (condition['lhs'] === '${hostSystemName}' ? hostPlatformOf(condition['rhs']) : Option.none()).pipe(
                      Option.orElse(() => (condition['rhs'] === '${hostSystemName}' ? hostPlatformOf(condition['lhs']) : Option.none())),
                      Option.map((host) => (type === 'equals' ? [host] : ALL_PLATFORMS.filter((each) => each !== host))),
                  ),
              ),
              Match.whenOr('inList', 'notInList', (type) =>
                  Option.map(condition['string'] === '${hostSystemName}' ? Option.liftPredicate(condition['list'], globalThis.Array.isArray) : Option.none(), (list) => {
                      const listed = Array.dedupe(Array.getSomes(list.map(hostPlatformOf)));
                      return type === 'inList' ? listed : ALL_PLATFORMS.filter((each) => !listed.includes(each));
                  }),
              ),
              Match.when('allOf', () =>
                  Option.flatMap(Option.liftPredicate(condition['conditions'], globalThis.Array.isArray), (conditions) => {
                      const constrained = Array.getSomes(conditions.map(conditionPlatforms));
                      return constrained.length === 0 ? Option.none() : Option.some(intersectPlatforms(constrained));
                  }),
              ),
              Match.when('anyOf', () => Option.flatMap(Option.liftPredicate(condition['conditions'], globalThis.Array.isArray), (conditions) => Option.map(Option.all(conditions.map(conditionPlatforms)), (resolved) => Array.dedupe(resolved.flat())))),
              Match.when('not', () => Option.map(conditionPlatforms(condition['condition']), (inner) => ALL_PLATFORMS.filter((each) => !inner.includes(each)))),
              Match.orElse(Option.none<readonly Platform[]>),
          )
        : Option.none();

const extractVcpkgCacheDirs = (options: Option.Option<string>, source: (at: string) => string, isContained: (relativePath: string) => boolean) =>
    Option.toArray(options)
        .flatMap(String.split(';'))
        .flatMap((flag) => {
            const match = /^--x-(?:buildtrees|packages)-root=(?<dir>.+)$/u.exec(flag);
            return match?.groups?.['dir'] === undefined ? [] : [source(match.groups['dir'])];
        })
        .filter(isContained);

const readTripletChain = (file: string, seen: ReadonlySet<string> = new Set()): Effect.Effect<readonly string[], PlatformError.PlatformError, FileSystem.FileSystem> =>
    seen.has(file)
        ? Effect.succeed([])
        : FileSystem.FileSystem.use((fs) => fs.readFileString(file)).pipe(
              Effect.flatMap(
                  Effect.fnUntraced(function* (text) {
                      const nextSeen = new Set(seen).add(file);
                      const baseDir = dirname(file);
                      const targets = Array.dedupe(
                          [...text.replaceAll(/#[^\n]*/gu, '').matchAll(TRIPLET_INCLUDE)].flatMap(({ groups }) => {
                              const ref = groups?.['file'];
                              return ref === undefined || ref.includes('${') ? [] : [resolve(baseDir, ref)];
                          }),
                      );
                      const nested = yield* Effect.forEach(targets, (at) => readTripletChain(at, nextSeen), { concurrency: 'unbounded' });
                      return [file, ...nested.flat()];
                  }),
              ),
              Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed([])),
          );

const findVcpkg = Effect.fnUntraced(function* ({ manifest: manifestDir, installed, triplet }: { readonly manifest: string; readonly installed: string; readonly triplet: string }, variable: (name: string) => Option.Option<string>, cwd: string) {
    const fs = yield* FileSystem.FileSystem;
    const readOptional = <S extends Schema.Decoder<unknown>>(schema: S, file: string) =>
        fs.readFileString(file).pipe(
            Effect.flatMap(fileApi.decode(schema, file)),
            Effect.asSome,
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        );
    const list = <S extends Schema.Decoder<unknown>>(schema: S, command: string, words: readonly string[]) =>
        fileApi.run(['vcpkg', command, '--x-json', '--x-wait-for-lock', `--x-install-root=${installed}`, ...words], { cwd }).pipe(Effect.flatMap(fileApi.decode(schema, `vcpkg ${command} --x-install-root=${installed}`)));
    const registries = yield* Effect.forEach(['vcpkg.json', 'vcpkg-configuration.json'], (file) => readOptional(Registries, join(manifestDir, file)), { concurrency: 'unbounded' });
    const collectOverlayDirs = (variableValue: Option.Option<string>, envName: string, key: 'overlay-ports' | 'overlay-triplets') =>
        Array.dedupe([
            ...[...Option.toArray(variableValue).flatMap(String.split(';')), ...(env[envName] ?? '').split(delimiter)].filter(String.isNonEmpty).map((at) => resolve(cwd, at)),
            ...Array.getSomes(registries)
                .flatMap((stated) => [stated.configuration, stated['vcpkg-configuration'], stated].flatMap((held) => held?.[key] ?? []))
                .map((at) => resolve(manifestDir, at)),
        ]);
    const portDirs = collectOverlayDirs(variable(OVERLAY_PORTS), OVERLAY_PORTS, 'overlay-ports');
    const tripletDirs = collectOverlayDirs(variable(OVERLAY_TRIPLETS), OVERLAY_TRIPLETS, 'overlay-triplets');
    const activeTriplets = Array.dedupe([triplet, ...Option.toArray(variable('VCPKG_HOST_TRIPLET'))]);
    const activeTripletSet = new Set(activeTriplets);
    const foundTriplets = yield* Effect.forEach(
        activeTriplets,
        (name) =>
            Effect.flatMap(
                Effect.findFirst(tripletDirs, (dir) => fs.exists(join(dir, `${name}.cmake`))),
                Option.match({ onNone: () => Effect.succeed(Array.empty<string>()), onSome: (dir) => readTripletChain(join(dir, `${name}.cmake`)) }),
            ),
        { concurrency: 'unbounded' },
    );
    const held = portDirs.length === 0 ? [] : Record.values(yield* list(InstalledPorts, 'list', []));
    const installedSpecs = Array.dedupeWith(
        held.filter((spec) => activeTripletSet.has(spec.triplet)),
        (left, right) => left.package_name === right.package_name && left.triplet === right.triplet,
    );
    const candidates = Array.cartesian(installedSpecs, portDirs).flatMap(([{ package_name: name, triplet: specTriplet }, overlay]) => [
        { name, triplet: specTriplet, root: overlay },
        { name, triplet: specTriplet, root: join(overlay, name) },
    ]);
    const declared = yield* Effect.filter(candidates, ({ name, root }) => Effect.map(readOptional(Port, join(root, 'vcpkg.json')), (port) => Option.getOrUndefined(port)?.name === name), { concurrency: 'unbounded' });
    const found = Array.dedupeWith(declared, (left, right) => left.name === right.name && left.triplet === right.triplet);
    const { results }: PortFilesData = found.length === 0 ? { results: {} } : yield* list(PortFiles, 'x-package-info', ['--x-installed', ...found.map(({ name, triplet: specTriplet }) => `${name}:${specTriplet}`)]);
    const ownedOf = (key: string) => (results[key]?.owns ?? []).flatMap((entry) => (entry.endsWith('/') ? [] : [join(installed, entry)]));
    const ports = Record.values(Array.groupBy(found, Struct.get('root'))).map((group) => ({
        name: group[0].name,
        root: group[0].root,
        directory: installed,
        artifacts: Array.dedupe(group.flatMap(({ name, triplet: specTriplet }) => ownedOf(`${name}:${specTriplet}`))),
    }));
    return { triplets: Array.dedupe(foundTriplets.flat()), ports };
});

const readTree = Effect.fnUntraced(function* (tree: string, preset: string, variables: readonly string[], context: createPlugin<Options>) {
    const { workspaceRoot } = context;
    const { record, folder, reply, index, failed, projects, targets, importedTargets, files, source, built, variable, tidy } = yield* fileApi(workspaceRoot, tree, preset, variables);
    const fs = yield* FileSystem.FileSystem;
    const cwd = join(workspaceRoot, tree);
    const stated = Option.all({ manifest: variable('VCPKG_MANIFEST_DIR'), installed: variable('VCPKG_INSTALLED_DIR'), triplet: variable('VCPKG_TARGET_TRIPLET') });
    const listed = fileApi.run(['ctest', '--test-dir', folder, '--show-only=json-v1'], { cwd }).pipe(Effect.flatMap(fileApi.decode(Tests, `ctest --test-dir ${folder}`)));
    const vcpkgData = Option.map(stated, (at) => findVcpkg(at, variable, cwd)).pipe(Effect.transposeOption);
    const [{ backtraceGraph, tests }, vcpkgResult] = yield* Effect.all([listed, vcpkgData], { concurrency: 'unbounded' });
    const { ports = [], triplets: rawTriplets = [] } = Option.getOrUndefined(vcpkgResult) ?? {};
    const triplets = rawTriplets.map(source);
    const normalizedPorts = ports.map(({ name, root, directory, artifacts }) => ({
        name,
        root: source(root),
        directory: source(directory),
        manifest: posix.join(source(root), 'vcpkg.json'),
        install: false,
        directories: Array.empty<{ readonly root: string; readonly directory: string; readonly install: boolean }>(),
        artifacts: artifacts.map(source),
    }));
    const portByFile = new Map(normalizedPorts.flatMap(({ root, artifacts }) => artifacts.map((artifact) => [artifact, root] as const)));
    const importedById = new Map(
        importedTargets.flatMap((target) => {
            const matched = [...(target.artifacts ?? []).map(({ path }) => built(path)), ...target.backtraceGraph.files.map(source)].find((path) => portByFile.has(path));
            const portRoot = matched === undefined ? undefined : portByFile.get(matched);
            return portRoot === undefined ? [] : [[target.id, { root: portRoot, interfaceSources: Array.empty<{ readonly path: string; readonly isGenerated?: boolean }>(), dependencies: target.dependencies }] as const];
        }),
    );
    const rooted = [...projects.map((project) => ({ ...project, manifest: posix.join(project.root, cmakeLists.filename), artifacts: Array.empty<string>() })), ...normalizedPorts];
    const sources = [...files.inputs.map(({ path }) => source(path)), ...triplets, ...targets.flatMap(({ sources: compiled = [], interfaceSources = [] }) => [...compiled, ...interfaceSources]).map(({ path }) => source(path))];
    const candidates = Array.dedupe([...rooted.map(Struct.get('manifest')), ...sources]).map(escapeGlob);
    const buildFolder = built('.');
    const held = new Set(
        (yield* Effect.tryPromise({
            try: () => context.multiGlob(candidates, buildFolder === '.' ? undefined : [posix.join(escapeGlob(buildFolder), '**')]),
            catch: (cause) => new Cause.UnknownError(cause, `Failed to query workspace files for ${tree}`),
        })).flat(),
    );
    const kept = rooted.filter((member) => held.has(member.manifest));
    const roots = new Set(kept.map(Struct.get('root')));
    const tested = new Set(tests.flatMap(({ backtrace }) => fileApi.findListFile(backtraceGraph, backtrace)).map((file) => source(dirname(file))));
    const ownById = new Map(targets.map((target) => [target.id, target] as const));
    const resolveTarget = (id: string) => ownById.get(id) ?? importedById.get(id);
    const linked = targets.flatMap(({ root, backtraceGraph: graph, linkLibraries = [], interfaceLinkLibraries = [], compileDependencies = [], interfaceCompileDependencies = [], objectDependencies = [], orderDependencies = [], dependencies = [] }) => {
        const transitive = new Set(dependencies.flatMap(({ id = '' }) => resolveTarget(id)?.dependencies ?? []).map(Struct.get('id')));
        const direct = dependencies.filter(({ id }) => !transitive.has(id));
        return [...linkLibraries, ...interfaceLinkLibraries, ...compileDependencies, ...interfaceCompileDependencies, ...objectDependencies, ...orderDependencies, ...direct].map(({ id = '', backtrace }) => ({ from: root, other: resolveTarget(id), at: fileApi.findListFile(graph, backtrace).map(source) }));
    });
    const edges = linked.flatMap(({ from, other, at }): readonly RawProjectGraphDependency[] => {
        const target = other?.root ?? from;
        const sourceFile = at.find((file) => held.has(file));
        const edge: RawProjectGraphDependency = sourceFile === undefined ? { source: from, target, type: DependencyType.implicit } : { source: from, target, type: DependencyType.static, sourceFile };
        return from === target || !roots.has(from) || !roots.has(target) ? [] : [edge];
    });
    const members = yield* Effect.forEach(
        kept,
        Effect.fnUntraced(function* ({ name, root, directory, install, directories, artifacts: installed, manifest: at }) {
            const own = targets.filter((target) => target.root === root);
            const buildable = own.filter(({ abstract }) => abstract !== true);
            const compiled = [...own.flatMap((target) => [...(target.sources ?? []), ...(target.interfaceSources ?? [])]), ...linked.filter(({ from }) => from === root).flatMap(({ other }) => other?.interfaceSources ?? [])].filter(({ isGenerated }) => isGenerated !== true).map(({ path }) => path);
            const packed = at.endsWith(cmakeLists.filename) && (yield* fs.exists(join(workspaceRoot, directory, 'CPackConfig.cmake')));
            return {
                name,
                root,
                directory,
                install,
                packed,
                versioned: packed && (yield* Effect.flatMap(fs.readFileString(join(workspaceRoot, at)), (text) => Effect.isSuccess(cmakeLists.findVersion(text, at)))),
                targets: Array.dedupe(buildable.map(Struct.get('name'))),
                languages: Array.dedupe(own.flatMap(({ compileGroups = [] }) => compileGroups.map(Struct.get('language')))),
                hasAbstractTargets: own.length > buildable.length,
                artifacts: [...installed, ...Array.dedupe(buildable.flatMap(({ artifacts = [] }) => artifacts).map(({ path }) => built(path)))],
                tested: directories.some((each) => tested.has(each.root) || tested.has(each.directory)),
                inputs: Array.dedupe([...compiled, ...own.flatMap((target) => target.backtraceGraph.files)].map(source)).filter((file) => held.has(file) && !context.ancestors(file).includes(root)),
            };
        }),
        { concurrency: 'unbounded' },
    );
    const inputs = Array.dedupe([...files.inputs.filter(({ isGenerated, isCMake }) => isGenerated !== true && isCMake !== true).map(({ path }) => source(path)), ...triplets]).filter((file) => held.has(file));
    const globs = (files.globsDependent ?? [])
        .filter(({ relative: base, paths }) => Array.isReadonlyArrayEmpty(paths) || paths.some((path) => inputs.includes(source(join(...Array.fromNullishOr(base), path)))))
        .map(({ expression, recurse }) => source(recurse === true ? join(dirname(expression), '**', basename(expression)) : expression));
    const manifests = Option.toArray(stated).map(({ manifest: manifestDir, installed }) => ({ manifest: source(join(manifestDir, 'vcpkg.json')), configuration: join(manifestDir, 'vcpkg-configuration.json'), installed: source(installed) }));
    return {
        preset,
        record,
        reply,
        index,
        failed,
        folder: buildFolder,
        folderAbsolute: folder,
        tidy,
        inputs,
        globs: Array.dedupe(globs).filter((at) => context.isContained(at) && !context.ancestors(at).includes(buildFolder)),
        vcpkg: manifests.find(({ manifest: manifestPath }) => inputs.includes(manifestPath)),
        cachePatterns: extractVcpkgCacheDirs(variable('VCPKG_INSTALL_OPTIONS'), source, context.isContained),
        members,
        edges,
    };
});

const evaluatePresent = Effect.fnUntraced(function* (file: string, tree: string, listFile: string, options: Options, context: createPlugin<Options>) {
    const { workspaceRoot } = context;
    const configureTarget = context.targetName('configure');
    const fs = yield* FileSystem.FileSystem;
    const listing = yield* fileApi.run(['cmake', '--list-presets=all'], { cwd: join(workspaceRoot, tree) });
    const shown = new Map(Array.chunksOf(listing.split(/^Available (?<kind>\w+) presets:$/mu).slice(1), 2).map(([kind, names = '']) => [kind, new Set(names.matchAll(/(?<=^ {2}").+?(?="(?: +- .*)?$)/gmu).map(([name]) => name))] as const));
    const { read, files, tracked, user, declared, byName, lineage, presetVariables, allVariables } = yield* fileApi.readPresets(workspaceRoot, tree, file);
    yield* fileApi.pruneRecords(workspaceRoot, tree, new Set(declared.map(Struct.get('name'))));
    const findPreset = (kind: 'build' | 'test' | 'package', configurePreset: string) => {
        const stated = read.flatMap(({ presets }) => presets[`${kind}Presets` as const] ?? []);
        const indexByName = Record.fromIterableWith(stated, (preset) => [preset.name, preset] as const);
        const configureOf = (preset: { readonly configurePreset?: string; readonly inherits?: string | readonly string[] }): Option.Option<string> =>
            Option.orElse(Option.fromUndefinedOr(preset.configurePreset), () => Array.findFirst(Array.ensure(preset.inherits ?? []), (parent) => Option.flatMap(Record.get(indexByName, parent), configureOf)));
        return stated.find((preset) => shown.get(kind)?.has(preset.name) === true && Option.contains(configureOf(preset), configurePreset))?.name;
    };
    const workflows = read.flatMap(({ presets }) => presets.workflowPresets ?? []);
    const planned = Array.isReadonlyArrayNonEmpty(workflows)
        ? workflows
              .filter(({ name }) => shown.get('workflow')?.has(name) === true)
              .map(({ name, steps }) => {
                  const step = (type: string) => steps.find((each) => each.type === type)?.name;
                  const configurePreset = Array.headNonEmpty(steps).name;
                  return { name, configure: configurePreset, build: step('build'), test: step('test'), package: step('package') ?? findPreset('package', configurePreset) };
              })
        : [...(shown.get('configure') ?? [])].map((name) => ({ name, configure: name, build: findPreset('build', name), test: findPreset('test', name), package: findPreset('package', name) }));
    const configures = Array.dedupe(planned.map(Struct.get('configure')));
    const families = Record.filter(
        Record.fromIterableWith(declared, ({ name }) => [name, configures.filter((preset) => lineage(preset).includes(name))] as const),
        Array.isReadonlyArrayNonEmpty,
    );
    const presetPlatforms = Record.fromIterableWith(configures, (name) => {
        const constrained = Array.getSomes(
            lineage(name)
                .flatMap((each) => Array.fromNullishOr(byName[each]))
                .map(({ condition }) => conditionPlatforms(condition)),
        );
        return [name, constrained.length === 0 ? undefined : intersectPlatforms(constrained)] as const;
    });
    const readings = Array.getSomes(yield* Effect.forEach(configures, (preset) => Effect.catchNoSuchElement(readTree(tree, preset, presetVariables(preset), context)), { concurrency: 'unbounded' }));
    const [top] = cmakeLists(yield* fs.readFileString(join(workspaceRoot, listFile)));
    const name = top === undefined || /\$(?:ENV|CACHE)?\{/u.test(top.value) ? basename(dirname(join(workspaceRoot, file))).toLowerCase() : top.value;
    const unread = Array.difference(configures, readings.map(Struct.get('preset')));
    const recordPaths = configures.map((preset) => fileApi.locateRecord(workspaceRoot, tree, preset, presetVariables(preset)));
    const replyStamps = readings.flatMap(({ record, reply, index, failed, folderAbsolute, vcpkg }) => [record, join(reply, index), join(folderAbsolute, 'CMakeCache.txt'), ...Array.fromNullishOr(failed), ...Array.fromNullishOr(vcpkg?.configuration)]);
    return {
        projects: inferProjects({ tree, name, presets: files, planned, configures, families, presetPlatforms, readings }, options, context),
        warnings: [
            ...(unread.length === 0 ? [] : [`${file}: no File API reply of configure presets ${unread.join(', ')}, nx run-many -t ${configureTarget} writes it`]),
            ...readings.flatMap(({ preset, failed }) => Array.fromNullishOr(failed).map((error) => `${file}: configure preset ${preset} failed at ${error} and keeps its earlier projects, nx run-many -t ${configureTarget} prints the failure`)),
        ],
        sources: Array.dedupe([...tracked, listFile, ...readings.flatMap(Struct.get('inputs'))]),
        installed: Array.dedupe([...Array.difference(Array.dedupe([user, ...files]), tracked).map((at) => join(workspaceRoot, at)), ...recordPaths, ...replyStamps]),
        environment: Array.dedupe([...allVariables, OVERLAY_PORTS, OVERLAY_TRIPLETS]),
        edges: Array.dedupeWith(
            readings.flatMap(Struct.get('edges')).toSorted((left, right) => Number(left.type !== DependencyType.static) - Number(right.type !== DependencyType.static)),
            (left, right) => left.source === right.source && left.target === right.target,
        ),
    };
});

const tidyConfigPaths = (root: string, folderAbsolute: string, config: string | undefined, context: createPlugin<Options>): readonly string[] => {
    const rel = config === undefined ? undefined : context.relativize(resolve(folderAbsolute, config));
    const single = rel !== undefined && context.isContained(rel) ? [rel] : [];
    return config === undefined ? [...context.ancestors(root), posix.join(root, '**')].map((at) => posix.join(at, '.clang-tidy')) : single;
};

const inferTarget = <R extends { readonly configuration: { readonly name: string } }>(executor: string, verb: string, rows: readonly R[], options: (row: R) => object, target: TargetConfiguration, release?: boolean) =>
    Array.match(rows, {
        onEmpty: () => [],
        onNonEmpty: (held) => [
            {
                verb,
                ...(release === true && { release: true }),
                target: {
                    executor,
                    options: options(held[0]),
                    configurations: Record.fromIterableWith(held, (row) => [row.configuration.name, options(row)] as const),
                    defaultConfiguration: held[0].configuration.name,
                    parallelism: false,
                    ...target,
                },
            },
        ],
    });

const inferProjects = (entry: EvaluatedTree, options: Options, context: createPlugin<Options>) => {
    const { tree, name: top, presets, planned, configures, families, presetPlatforms, readings } = entry;
    const cmakeExecutor = context.executor('cmake');
    const buildTarget = context.targetName('build');
    const configurations = planned.flatMap((plan) =>
        readings
            .filter(({ preset }) => preset === plan.configure)
            .map((reading) => ({
                ...reading,
                ...plan,
                step: { configure: plan.configure, build: plan.build === undefined ? ([locate(tree, reading.folder)] as const) : (['--preset', plan.build] as const) },
            })),
    );
    const roots = new Map([tree, ...configurations.flatMap(({ members }) => members.map(Struct.get('root')))].map((root) => [root, root] as const));
    const projects = Record.fromIterableWith(roots.keys(), (root) => {
        const rows = configurations.flatMap((configuration) =>
            configuration.members
                .filter((member) => member.root === root)
                .map((member) => ({
                    configuration,
                    member,
                    test: member.tested ? configuration.test : undefined,
                    builtStep: { configure: configuration.configure, ...(member.targets.length > 0 && { build: configuration.step.build }) },
                })),
        );
        const name = rows[0]?.member.name ?? top;
        const contained = rows.filter(({ configuration }) => context.isContained(configuration.folder));
        const building = contained.filter(({ member, configuration }) => configuration.tidy.length === 0 && member.targets.length + member.artifacts.length > 0).toSorted((left, right) => Number(right.test !== undefined) - Number(left.test !== undefined));
        const linted = contained.filter(({ member, configuration }) => configuration.tidy.length > 0 && configuration.tidy.every(({ fixesDir }) => fixesDir === undefined) && configuration.tidy.some(({ language }) => member.languages.includes(language)));
        const fixing = contained.filter(({ member, configuration }) => configuration.tidy.some(({ fixesDir, language }) => fixesDir !== undefined && member.languages.includes(language)));
        const tested = contained.flatMap((row) => Array.fromNullishOr(row.test).map((preset) => ({ ...row, preset })));
        const installing = building.filter(({ member }) => member.install);
        const covered = Array.dedupe(tested.flatMap(({ configuration, member }) => configuration.members.filter((other) => other.tested && other.targets.length > 0 && other.directory !== member.directory && context.ancestors(other.directory).includes(member.directory)).map(Struct.get('name'))));
        const packing = Array.dedupeWith(
            building.flatMap((row) => Array.fromNullishOr(row.member.packed ? row.configuration.package : undefined).map((preset) => ({ ...row, preset }))),
            (left, right) => left.preset === right.preset,
        );
        const manifests = Array.dedupeWith(
            configurations.flatMap(({ vcpkg }) => Array.fromNullishOr(vcpkg)).filter(({ manifest: manifestPath }) => findProjectForPath(manifestPath, roots) === root),
            (left, right) => left.manifest === right.manifest,
        );
        const filesFor = (selected: readonly { readonly configuration: TreeReading; readonly member: TreeMember }[]) =>
            Array.dedupe([...presets, ...selected.flatMap(({ configuration, member }) => [...configuration.inputs.filter((input) => (findProjectForPath(input, roots) ?? tree) === tree), ...member.inputs])]).filter((file) => !context.ancestors(file).includes(root) && file !== root);
        const tidyConfigs = (selected: readonly { readonly configuration: TreeReading }[]) => selected.flatMap(({ configuration }) => configuration.tidy.flatMap(({ config }) => tidyConfigPaths(root, configuration.folderAbsolute, config, context)));
        const programs = Array.dedupe(linted.flatMap(({ configuration }) => configuration.tidy.flatMap(({ launcher }) => launcher.split(';', 1)))).filter((program) => !posix.isAbsolute(program));
        const configuring = root === tree && configures.length > 0;
        const configuredInputs = [...Array.dedupe([...presets, ...configurations.flatMap(({ inputs, globs }) => [...inputs, ...globs])]).map(workspacePath), ...HOST];
        const versioned = packing.some(({ member }) => member.versioned);
        const cmakeRow = (verb: string, target: TargetConfiguration, tool?: string) => ({ verb, ...(tool !== undefined && { tool }), target: { executor: cmakeExecutor, parallelism: false, ...target } });
        const targetRows = [
            ...inferTarget(cmakeExecutor, 'build', building, ({ builtStep, member }) => ({ tree, presets: [builtStep], outputs: member.artifacts.map(workspacePath) }), {
                cache: true,
                inputs: [...SOURCES, ...filesFor(building).map(workspacePath), ...HOST],
                metadata: building.some(({ member }) => member.targets.length > 0)
                    ? { description: `Builds ${name} targets with CMake`, help: { command: 'cmake --build', example: { args: ['--verbose'] } } }
                    : { description: `Installs vcpkg port ${name} by configuring a CMake tree with cmake --preset`, help: { command: 'cmake --help', example: { args: ['--fresh'] } } },
            }),
            ...(configuring
                ? [
                      cmakeRow(
                          'check',
                          {
                              inputs: configuredInputs,
                              options: { tree, presets: configures.map((configure) => ({ configure })), graphed: true },
                              cache: true,
                              metadata: { description: `Validates CMake configure presets of ${name} and verifies no ungraphed projects were added`, help: { command: 'cmake --help', example: { args: ['--fresh'] } } },
                          },
                          'cpp',
                      ),
                      cmakeRow('configure', {
                          inputs: configuredInputs,
                          options: { tree, presets: configures.map((configure) => ({ configure })) },
                          configurations: { ...Record.fromIterableWith(planned, (plan) => [plan.name, { presets: [{ configure: plan.configure }] }] as const), ...Record.map(families, (held) => ({ presets: held.map((configure) => ({ configure })) })) },
                          metadata: { description: `Configures CMake preset trees of ${name} and records File API replies`, help: { command: 'cmake --help', example: { args: ['--fresh'] } } },
                      }),
                  ]
                : []),
            ...(linted.length > 0
                ? [
                      cmakeRow(
                          'check',
                          {
                              options: { tree, presets: linted.map(({ configuration }) => configuration.step) },
                              configurations: Record.fromIterableWith(linted, ({ configuration }) => [configuration.name, { presets: [configuration.step] }] as const),
                              cache: true,
                              inputs: [...SOURCES, ...Array.dedupe([...filesFor(linted), ...tidyConfigs(linted)]).map(workspacePath), ...HOST, ...programs.map((program) => ({ runtime: `${quoteShellArg(program)} --version` }))],
                              metadata: { description: `Checks ${name} with clang-tidy through CMake lint presets`, help: { command: 'cmake --build', example: { args: ['--verbose'] } } },
                          },
                          configuring ? 'clang-tidy' : undefined,
                      ),
                  ]
                : []),
            ...(fixing.length > 0
                ? [
                      cmakeRow('fix', {
                          options: { tree, presets: fixing.map(({ configuration }) => configuration.step), applyFixes: true },
                          configurations: Record.fromIterableWith(fixing, ({ configuration }) => [configuration.name, { presets: [configuration.step] }] as const),
                          inputs: [...SOURCES, ...Array.dedupe([...filesFor(fixing), ...tidyConfigs(fixing)]).map(workspacePath), ...HOST],
                          metadata: { description: `Applies clang-tidy fixes exported by CMake fix presets to ${name}`, help: { command: 'clang-apply-replacements --help', example: { args: ['--ignore-insert-conflict'] } } },
                      }),
                  ]
                : []),
            ...inferTarget(cmakeExecutor, 'test', tested, ({ preset, member, configuration: { configure } }) => ({ tree, presets: [{ configure }], commands: [['ctest', '--preset', preset, '--test-dir', locate(tree, member.directory)]] }), {
                cache: true,
                dependsOn: [`^${buildTarget}`, ...(building.length > 0 ? [buildTarget] : []), ...(covered.length > 0 ? [{ projects: covered, target: buildTarget }] : [])],
                inputs: [...SOURCES, ...filesFor(tested).map(workspacePath), ...HOST, ...(covered.length > 0 ? [{ input: 'default', projects: covered }] : [])],
                metadata: { description: `Runs CTest suites of ${name}`, help: { command: 'ctest --help', example: { args: ['--output-on-failure'] } } },
            }),
            ...inferTarget(cmakeExecutor, 'install', installing, ({ member, configuration: { configure } }) => ({ tree, presets: [{ configure }], commands: [['cmake', '--install', locate(tree, member.directory)]] }), {
                dependsOn: [buildTarget],
                inputs: [...SOURCES, ...filesFor(installing).map(workspacePath), ...HOST],
                metadata: { description: `Installs ${name} under the install prefix of its configure preset or a --prefix argument`, help: { command: 'cmake --install', example: { args: ['--prefix', 'stage'] } } },
            }),
            ...inferTarget(
                cmakeExecutor,
                'pack',
                packing,
                ({ preset, builtStep, member: { directory }, configuration: { folder } }) => {
                    const archives = options.outputPath === undefined ? posix.join(directory, 'packages') : posix.join(context.resolveOutput(options.outputPath, root, name), 'cpack');
                    const packed = ['cpack', '--preset', preset, '--config', locate(folder, posix.join(directory, 'CPackConfig.cmake')), '-B', locate(folder, directory), '-D', `CPACK_OUTPUT_FILE_PREFIX=${locate(folder, archives)}`];
                    return { tree, presets: [builtStep], commands: [['cmake', '-E', 'rm', '-rf', locate(tree, archives)], packed], outputs: [workspacePath(archives)] };
                },
                {
                    cache: true,
                    inputs: [...SOURCES, ...filesFor(packing).map(workspacePath), ...HOST],
                    metadata: { description: `Packages ${name} with CPack`, help: { command: 'cpack --help', example: { args: ['--verbose'] } } },
                },
                versioned,
            ),
            ...(manifests.length > 0
                ? [
                      {
                          verb: 'upgrade',
                          tool: 'vcpkg',
                          target: {
                              executor: context.nxExecutor('upgrade'),
                              options: {
                                  cwd: root,
                                  commands: manifests.map(({ manifest: manifestPath, installed }) => {
                                      const apply = ['vcpkg', 'x-update-baseline', `--x-manifest-root=${locate(root, posix.dirname(manifestPath))}`, `--x-install-root=${locate(root, installed)}`, '--x-wait-for-lock'] as const;
                                      return { apply, preview: [...apply, '--dry-run', '--quiet'] as const };
                                  }),
                              },
                              inputs: manifests.map(({ manifest: manifestPath }) => workspacePath(posix.join(escapeGlob(posix.dirname(manifestPath)), '{vcpkg,vcpkg-configuration}.json'))),
                              metadata: {
                                  description: `Moves the baselines of ${manifests.map(Struct.get('manifest')).join(', ')} to the newest commit of each registry`,
                                  help: { command: 'vcpkg help x-update-baseline', example: { options: { dryRun: true } } },
                              },
                          },
                      },
                  ]
                : []),
        ];
        const activeRows = [...building, ...linted, ...fixing, ...tested];
        const sourceRows = activeRows.length > 0 ? activeRows : rows;
        const activePlatformSets = (configuring ? configures : sourceRows.map(({ configuration }) => configuration.configure)).map((preset) => presetPlatforms[preset]);
        const uniquePlatforms = activePlatformSets.length > 0 && activePlatformSets.every(Predicate.isNotUndefined) ? Array.dedupe(activePlatformSets.flat()).toSorted() : [];
        const platforms = uniquePlatforms.length > 0 && uniquePlatforms.length < ALL_PLATFORMS.length ? uniquePlatforms : undefined;
        const treeCleanPatterns = Array.dedupe([...(configuring ? readings.map(Struct.get('folder')).filter(context.isContained) : []), ...manifests.map(Struct.get('installed')).filter(context.isContained)]);
        const treeCachePatterns = configuring ? Array.dedupe(readings.flatMap(Struct.get('cachePatterns'))) : [];
        const clean =
            configuring || manifests.length > 0
                ? {
                      ...(treeCleanPatterns.length > 0 && { patterns: treeCleanPatterns }),
                      ...(treeCachePatterns.length > 0 && { cachePatterns: treeCachePatterns }),
                      ...(manifests.length > 0 && { cacheFolders: VCPKG_CACHE_FOLDERS }),
                  }
                : undefined;
        const project = {
            name,
            ...(platforms !== undefined && { metadata: { platforms } }),
            ...(versioned && { release: {} }),
            ...(clean !== undefined && { clean }),
            targets: targetRows,
        };
        return [root, Option.liftPredicate(project, () => rows.some(({ member }) => member.hasAbstractTargets) || targetRows.length > 0)] as const;
    });
    return Record.getSomes(projects);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: '**/CMakePresets.json',
    options: Options,
    technology: 'cpp',
    versionActions: true,
    dependencies: true,
    nodes: Effect.fnUntraced(function* (file, options, context) {
        const tree = posix.dirname(file);
        const listFile = posix.join(tree, cmakeLists.filename);
        const present = yield* FileSystem.FileSystem.use((fs) => fs.exists(join(context.workspaceRoot, listFile)));
        return present ? yield* evaluatePresent(file, tree, listFile, options, context) : { sources: [file], installed: [join(context.workspaceRoot, listFile)] };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
