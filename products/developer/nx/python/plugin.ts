import { lstatSync, opendirSync, readlinkSync } from 'node:fs';
import { basename, join, posix, resolve } from 'node:path';
import { argv, env } from 'node:process';
import { escapeGlob, hashArray, type TargetConfiguration } from '@nx/devkit';
import { hashObject, quoteShellArg } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { Plugin } from '@rasm/nx/plugin';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { inc, major, minor, minSatisfying, RANGE_PATTERN } from '@renovatebot/pep440';
import { Array, Effect, FileSystem, Function, Glob, identity, Iterable, Option, Order, Predicate, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'pyproject.toml';
const LOCK = 'uv.lock';
const BLENDER_MANIFEST = 'blender_manifest.toml';
const PYTEST = { 'pytest.toml': [], '.pytest.toml': [], 'pytest.ini': [], '.pytest.ini': [], [MANIFEST]: ['tool', 'pytest'], 'tox.ini': ['pytest'], 'setup.cfg': ['tool:pytest'] } as const;
const CLAUSES = new RegExp(RANGE_PATTERN, 'giu');
const STUBS = '*.pyi';
const PYTHON: readonly string[] = ['*.py', STUBS];
const TYPED_SOURCES = [...PYTHON, 'py.typed'];
const BENCHMARKS = 'bench_*.py';
const DISCOVERY_ENVIRONMENT = ['UV_CONFIG_FILE', 'UV_NO_CONFIG', 'UV_PREVIEW_FEATURES', 'UV_PYTHON', 'UV_PYTHON_PREFERENCE'];
const RESOLUTION_ENVIRONMENT = [...DISCOVERY_ENVIRONMENT, 'UV_PYTHON_ARCH', 'UV_PYTHON_DOWNLOADS'];
const UV_ENVIRONMENT = [...RESOLUTION_ENVIRONMENT, 'CC', 'CXX', 'SDKROOT', 'MACOSX_DEPLOYMENT_TARGET', 'CMAKE_PREFIX_PATH', 'CPATH', 'HDF5_DIR', 'PKG_CONFIG_PATH', 'CFLAGS', 'CPPFLAGS', 'CXXFLAGS', 'LDFLAGS'];
const METADATA_VERSION = 'preview';

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        ...Struct.Record(['outputPath', 'environmentPath', 'benchmarkPath', 'baselinesPath', 'ledgerPath'], Schema.optionalKey(Schema.NonEmptyString)),
    }),
) {}

class ProjectManifest extends Schema.Opaque<ProjectManifest>()(
    Schema.Struct({
        version: Schema.String,
        'requires-python': Schema.String,
        classifiers: Schema.Array(Schema.String),
        dynamic: Schema.Array(Schema.String),
        ...Struct.Record(['scripts', 'gui-scripts'], Schema.Record(Schema.String, Schema.String)),
        'entry-points': Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.String)),
    }).mapFields(Struct.map(Schema.optionalKey)),
) {}

class Indexes extends Schema.Opaque<Indexes>()(Schema.Struct({ name: Schema.String, 'publish-url': Schema.String }).mapFields(Struct.map(Schema.optionalKey)).pipe(Schema.Array)) {}
const Patterns = Schema.Struct({ python_files: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.String)])), timeout: Schema.optionalKey(Schema.Unknown) });
const Settings = Patterns.mapFields(Struct.assign({ ini_options: Schema.optionalKey(Patterns), pytest: Schema.optionalKey(Patterns) }));
const Links = Schema.Struct({ name: Schema.String, id: Schema.String }).pipe(Schema.Array, Schema.optionalKey);

class Metadata extends Schema.Opaque<Metadata>()(
    Schema.Struct({
        workspace: Schema.Struct({ path: Schema.String, id: Schema.String }),
        members: Schema.Array(Schema.Struct({ name: Schema.String, path: Schema.String, id: Schema.String })),
        resolution: Schema.Record(
            Schema.String,
            Schema.Struct({
                name: Schema.optionalKey(Schema.String),
                version: Schema.optionalKey(Schema.String),
                source: Schema.Struct({ editable: Schema.String, virtual: Schema.String, directory: Schema.String, path: Schema.String }).mapFields(Struct.map(Schema.optionalKey)).pipe(Schema.optionalKey),
                dependencies: Schema.Array(Schema.Struct({ id: Schema.String })),
                dependency_groups: Links,
                optional_dependencies: Links,
            }),
        ),
    }),
) {}

const decodeMetadata = Schema.decodeEffect(Schema.fromJsonString(Metadata.mapFields(Struct.assign({ schema: Schema.Struct({ version: Schema.Literal(METADATA_VERSION) }) }))));
const decodeProject = Schema.decodeUnknownOption(ProjectManifest);
const decodeEditables = Schema.decodeUnknownOption(Schema.Array(Schema.NonEmptyString));
const decodeIndexes = Schema.decodeUnknownOption(Indexes);
const decodeRange = Schema.decodeUnknownOption(Schema.String);
const decodePytest = Schema.decodeUnknownOption(Settings);

// --- [OPERATIONS] ----------------------------------------------------------------------

const outermostRoots = (roots: readonly string[]) => {
    const distinct = new Set(roots);
    return distinct
        .values()
        .filter((at) => distinct.isDisjointFrom(new Set(NxWorkspace.ancestors(at))))
        .toArray();
};

const option = (name: string, value: string | undefined): readonly string[] => Array.fromNullishOr(value).flatMap((held) => [name, held]);
const excluding = (at: string) => `!${NxWorkspace.fileset(at, '**', '*')}`;

const buildDependencyGraph = (resolution: Metadata['resolution'], follow: Predicate.Predicate<string> = Function.constTrue) => {
    const graph = Reach(
        Record.keys(resolution),
        Record.toEntries(resolution).flatMap(([id, { dependencies }]) => (follow(id) ? dependencies.map((dependency) => [id, dependency.id] as const) : [])),
    );
    return (starts: readonly string[]): ReadonlySet<string> => {
        const reached = graph.reach(starts);
        return new Set(Array.isReadonlyArrayEmpty(reached) ? starts : reached);
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${LOCK}`,
    options: Options,
    technology: 'python',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const [fs, { run }, { Ini, Toml }] = yield* Effect.all([FileSystem.FileSystem, Effect.promise(() => import('@rasm/process/child/run')), Effect.promise(() => import('effect/encoding'))]);
        const configRoots = context.configFiles.map(posix.dirname);
        const [shallowest = '.'] = Array.sortWith(configRoots, (at) => NxWorkspace.ancestors(at).length, Order.Number);
        const pythonEnvironment = UV_ENVIRONMENT.map((name) => env[name] ?? '');
        const loaded = yield* Effect.forEach(
            context.configFiles,
            Effect.fnUntraced(function* (lock: string) {
                const uv = ['uv', '--color', 'never', 'workspace'] as const;
                const lockFolder = join(context.workspaceRoot, posix.dirname(lock));
                const reply = yield* Effect.result(run([...uv, 'metadata', '--project', '.', '--frozen', '--output-version', METADATA_VERSION, '--quiet'], { cwd: lockFolder, env: { UV_PROJECT_ENVIRONMENT: posix.join(LOCK, 'environment') } }));
                const metadata: Metadata = yield* Result.match(reply, {
                    onSuccess: ({ stdout }) => decodeMetadata(stdout),
                    onFailure: (refusal) =>
                        Effect.mapBoth(Effect.all({ names: run([...uv, 'list', '--project', '.'], { cwd: lockFolder }), locations: run([...uv, 'list', '--project', '.', '--paths'], { cwd: lockFolder }) }, { concurrency: 'unbounded' }), {
                            onFailure: () => refusal,
                            onSuccess: ({ names, locations }): Metadata => ({
                                workspace: { path: lockFolder, id: lockFolder },
                                members: Iterator.zipKeyed({ name: String.linesIterator(names.stdout), path: String.linesIterator(locations.stdout) })
                                    .map(({ name, path }) => ({ name, path, id: name }))
                                    .toArray(),
                                resolution: {},
                            }),
                        }),
                });
                const { resolution } = metadata;
                const root = context.relativize(metadata.workspace.path);
                const members = metadata.members.map(({ name, id, path }) => ({ name, id, root: context.relativize(path), named: true }));
                const locals = Record.filterMap(resolution, ({ source }) => Result.map(Result.fromNullishOr(source?.editable ?? source?.virtual ?? source?.directory ?? source?.path, Function.constVoid), context.relativize));
                const roots = Array.dedupe([...members.map(Struct.get('root')), root]);
                const sources = [
                    `**/${LOCK}`,
                    escapeGlob(posix.join(root, 'uv.toml')),
                    ...[...Array.cartesianWith(Array.dedupe([...roots, ...Record.values(locals)].flatMap(NxWorkspace.ancestorsOrSelf)), Record.keys(PYTEST), posix.join), ...Array.cartesianWith(roots, ['project.json', 'package.json', BLENDER_MANIFEST, '__init__.py'], posix.join)].map(escapeGlob),
                    ...Array.dedupe(Record.values(locals)).map((at) => posix.join(escapeGlob(at), '**', BLENDER_MANIFEST)),
                ];
                const files = new Set((yield* context.glob(sources)).flat());
                const projects = Array.dedupeWith([...members, { name: basename(metadata.workspace.path), id: metadata.workspace.id, root, named: !files.has(posix.join(root, 'project.json')) && !files.has(posix.join(root, 'package.json')) }], (self, that) => self.root === that.root);
                const tables = new Map(
                    yield* Effect.validate(
                        files.values().filter((at) => posix.basename(at) in PYTEST),
                        (at) =>
                            fs.readFileString(join(context.workspaceRoot, at)).pipe(
                                Effect.flatMap((text) => (posix.extname(at) === '.toml' ? Effect.fromResult(Toml.parse(text)) : Effect.succeed(Ini.parse(text)))),
                                Effect.mapBoth({ onFailure: (cause) => ({ at, cause }), onSuccess: (table) => [at, table] as const }),
                            ),
                        { concurrency: 'unbounded' },
                    ).pipe(Effect.mapError((failures) => NxError.of({ _tag: 'Undecodable', files: Array.map(failures, Struct.get('at')) }, lock, failures.map(Struct.get('cause'))))),
                );
                const read = (file: string, keys: readonly string[]) => keys.reduce<unknown>((table, key) => (Predicate.hasProperty(table, key) ? table[key] : undefined), tables.get(file));
                const manifests = Record.map(locals, (at) => {
                    const manifest = posix.join(at, MANIFEST);
                    return {
                        project: Option.getOrUndefined(decodeProject(read(manifest, ['project']))),
                        editables: Option.getOrElse(decodeEditables(read(manifest, ['tool', 'hatch', 'build', 'dev-mode-dirs'])), Array.empty)
                            .map((directory) => context.relativize(resolve(context.workspaceRoot, at, directory)))
                            .filter(NxWorkspace.isWorkspacePath),
                    };
                });
                const providers = new Map(
                    Map.groupBy(
                        Record.toEntries(resolution).filter(([id]) => !(id in locals)),
                        ([, { name }]) => name,
                    )
                        .entries()
                        .map(([name, rows]) => [name, new Set(rows.map(([id]) => id))]),
                );
                const dependencies = (id: string) => (resolution[id]?.dependencies ?? []).map(Struct.get('id'));
                const extras = (id: string) => [id, ...(resolution[id]?.optional_dependencies ?? []).map(Struct.get('id'))];
                const localNames = (ids: Iterable<string>, nameFor: (root: string, distribution: string) => string = (_, distribution) => distribution) =>
                    Array.dedupe(Iterator.from(ids).flatMap((id) => Option.zipWith(Record.get(locals, id), Option.fromUndefinedOr(resolution[id]?.name), nameFor).pipe(Option.toArray))).toSorted();
                const reach = buildDependencyGraph(resolution);
                const localRoots = new Set(Record.values(locals));
                const manifestOwners = new Set(
                    files
                        .values()
                        .filter((at) => posix.basename(at) === BLENDER_MANIFEST)
                        .flatMap((at) => Array.fromNullishOr(NxWorkspace.ancestors(at).find((folder) => localRoots.has(folder)))),
                );
                const hosts = new Set(Record.keys(Record.filter(locals, (at) => manifestOwners.has(at))));
                const owned = new Set([...Record.keys(locals), ...Record.values(resolution).flatMap(({ dependency_groups = [], optional_dependencies = [] }) => [...dependency_groups, ...optional_dependencies].map(Struct.get('id')))]);
                const reachDeclared = buildDependencyGraph(resolution, (id) => owned.has(id));
                const workspaceProject = members.find((member) => member.root === root);
                const shared = UndefinedOr.map(workspaceProject, ({ id }) => resolution[id]?.dependency_groups) ?? [];
                const workspaceGroups = members.flatMap(({ id }) => resolution[id]?.dependency_groups ?? []);
                const groupClosures = new Map<string, ReadonlySet<string>>();
                const resolutionInputs = [
                    ...['.python-version', '.python-versions', 'uv.toml'].map((file) => NxWorkspace.fileset(root, file)),
                    NxWorkspace.fileset(lock),
                    { runtime: 'python --version' },
                    { runtime: 'uv --color never --project . self version --short' },
                    context.platformInput,
                    ...RESOLUTION_ENVIRONMENT.map((name) => ({ env: name })),
                ];
                const locking = [
                    ...tables
                        .keys()
                        .filter((at) => posix.basename(at) === MANIFEST)
                        .map((file) => NxWorkspace.fileset(file)),
                    ...resolutionInputs,
                ];
                const memberRoots = new Set(members.map(Struct.get('root')));
                const parents = new Set(roots.flatMap(NxWorkspace.ancestors));
                const rootManifest = posix.join(root, MANIFEST);
                const publishIndex = option('--index', Option.getOrElse(decodeIndexes(read(rootManifest, ['tool', 'uv', 'index'])), Array.empty<Indexes[number]>).find((row) => row['publish-url'] !== undefined)?.name);
                const rootRange = Option.getOrUndefined(decodeRange(read(rootManifest, ['project', 'requires-python'])));
                return {
                    sources,
                    environment: context.options.environmentPath === undefined ? DISCOVERY_ENVIRONMENT : UV_ENVIRONMENT,
                    warnings: reply.pipe(Result.getFailure, Option.toArray).map(({ message }) => `no checker, test, or build target from ${lock}, uv lock rewrites it: ${message}`),
                    members: projects.map((member) => {
                        const { dependency_groups: own = [], source, version = '*' } = { ...resolution[member.id] };
                        const owner = member.root === root;
                        const ancestors = NxWorkspace.ancestorsOrSelf(member.root);
                        const entryIds = [member.id, ...(owner ? members.map(Struct.get('id')) : [])].flatMap(extras);
                        const declaredClosure = reachDeclared(entryIds);
                        const pytestSettings = Array.findFirst(Array.cartesian(ancestors, Record.toEntries(PYTEST)), ([at, [file, keys]]) => decodePytest(read(posix.join(at, file), keys))).pipe(Option.map(({ pytest, ini_options, ...settings }) => ({ ...pytest, ...ini_options, ...settings })));
                        const patterns = pytestSettings.pipe(Option.flatMapNullishOr(Struct.get('python_files')), Option.match({ onNone: () => ['test_*.py', '*_test.py'], onSome: (held) => (Predicate.isString(held) ? held.split(/\s+/u).filter(String.isNonEmpty) : held) }));
                        const { classifiers = [], dynamic = [], scripts = {}, 'gui-scripts': guiScripts = {}, version: declared, 'requires-python': range = rootRange } = manifests[member.id]?.project ?? {};
                        const packaged = source?.directory !== undefined || source?.editable !== undefined;
                        const versioned = packaged && declared !== undefined && !dynamic.includes('version');
                        const resolvePath = (template: string | undefined) => UndefinedOr.map(template, (at) => context.resolveOutput(at, member.root, member.name));
                        const outputPath = resolvePath(context.options.outputPath);
                        const environmentPath = resolvePath(context.options.environmentPath);
                        const base = files.has(posix.join(member.root, '__init__.py')) ? posix.dirname(member.root) : member.root;
                        const folder = outputPath ?? posix.join(root, 'dist');
                        const distribution = `${member.name.replaceAll('-', '_')}-${version}`;
                        const exclusions = [folder, ...Array.fromNullishOr(environmentPath)].flatMap((at) => (NxWorkspace.ancestorsOrSelf(at).includes(member.root) ? [excluding(at)] : []));
                        const projectFiles = ['{projectRoot}/**/*', ...exclusions];
                        const bounds = Array.fromNullishOr(range)
                            .flatMap((specifier) => specifier.matchAll(CLAUSES).toArray())
                            .flatMap(({ groups }) => Array.fromNullishOr(groups?.['version']))
                            .flatMap((bound) => [bound, ...Array.fromNullishOr(inc(bound, 'patch')), ...Array.fromNullishOr(inc(bound, 'minor'))]);
                        const python = Array.fromNullishOr(range)
                            .flatMap((specifier) => Array.fromNullishOr(minSatisfying(bounds, specifier)))
                            .flatMap((lowest) => ['--python-version', `${major(lowest)}.${minor(lowest)}`]);
                        const nxName = context.readProjectName(member.root, member.name);
                        const cachePath = (tool: string) => posix.join('.cache', tool, NxWorkspace.slug(nxName));
                        const cache = (tool: string) => posix.relative(base, cachePath(tool));
                        const configuration = (tool: string) =>
                            UndefinedOr.map(
                                ancestors.map((at) => posix.join(at, MANIFEST)).find((file) => read(file, ['tool', tool]) !== undefined),
                                (file) => posix.relative(base, file),
                            );
                        const leaves = memberRoots.has(member.root) && !parents.has(member.root) ? [member.root] : [];
                        const others = owner ? projects.filter((other) => other.root !== member.root) : [];
                        const otherRoots = new Set(others.map(Struct.get('root')));
                        const namedInput = context.input(member.root);
                        const environment = (tool: string, matches: readonly string[], groupName?: string) =>
                            Result.gen(function* () {
                                const packages = yield* Result.fromNullishOr(providers.get(tool), Function.constVoid);
                                const included = !declaredClosure.isDisjointFrom(packages);
                                const eligible = [...own, ...shared].filter((candidate) => (groupName === undefined ? candidate.name !== 'bench' : candidate.name === groupName));
                                const group = eligible.find(({ id }) => dependencies(id).some((dependency) => packages.has(dependency))) ?? (included && groupName === undefined ? undefined : eligible.find(({ id }) => !groupClosures.getOrInsertComputed(id, () => reachDeclared([id])).isDisjointFrom(packages)));
                                yield* Result.liftPredicate((groupName === undefined && included) || group !== undefined, identity, Function.constVoid);
                                const shadowed = own.some((row) => row.name === group?.name && row.id !== group.id);
                                const allPackages = owner || shadowed;
                                const selection = allPackages ? ['--all-packages'] : ['--package', member.name];
                                const groups = group === undefined ? [] : (allPackages ? workspaceGroups : [group]).filter(({ name }) => name === group.name).map(Struct.get('id'));
                                const selected = shadowed ? members.map(Struct.get('id')).flatMap(extras) : entryIds;
                                const editables = Array.dedupe(Iterator.from(reach([...selected, ...groups])).flatMap((id) => manifests[id]?.editables ?? [])).toSorted();
                                const importInputs = [...editables.map((directory) => NxWorkspace.fileset(directory, '**', '*')), ...(editables.length > 0 ? [{ runtime: ['node', context.relativize(import.meta.filename), ...editables].map(quoteShellArg).join(' ') }] : [])];
                                const loads = Array.some<string>((kind) => !kind.endsWith('.plugins') || kind === `${tool}.plugins`);
                                const plugins = groups.flatMap(dependencies).filter((id) => {
                                    const declaring = manifests[id]?.project;
                                    return (matches.includes(STUBS) || !(declaring?.classifiers ?? []).includes('Typing :: Stubs Only')) && Array.match(Record.keys(declaring?.['entry-points'] ?? {}), { onEmpty: Function.constTrue, onNonEmpty: loads });
                                });
                                return { group: group?.name, selection, importInputs, plugins: localNames(plugins, context.readProjectName).filter((name) => name !== nxName) };
                            });
                        const check = (
                            command: Array.NonEmptyReadonlyArray<string>,
                            {
                                cwd = base,
                                folders = leaves,
                                list = identity<readonly string[]>,
                                matches = PYTHON,
                                ignore = Array.empty<string>(),
                                inputGlobs = TYPED_SOURCES,
                                configs = ['mypy.ini', '.mypy.ini', MANIFEST, 'setup.cfg'],
                                variables = ['MYPYPATH'],
                                assignments = Record.empty<string, string>(),
                                resolves = true,
                                locked = false,
                                scoped = false,
                                select = (globs: readonly string[]) => environment(Array.headNonEmpty(command), globs),
                            } = {},
                        ) =>
                            Result.gen(function* () {
                                yield* Result.liftPredicate(folders, Array.isReadonlyArrayNonEmpty, Function.constVoid);
                                const { group, selection, importInputs, plugins } = yield* select(matches);
                                const venv = UndefinedOr.map(environmentPath, (at) => posix.relative(root, posix.join(at, hashArray([root, ...selection, ...pythonEnvironment]), group ?? '.venv')));
                                const entryEnv = { ...assignments, ...(scoped && { UV_LOCKED: 'true' }), ...UndefinedOr.match(venv, { onUndefined: () => ({ VIRTUAL_ENV: '' }), onDefined: (at) => ({ UV_PROJECT_ENVIRONMENT: at, UV_COMPILE_BYTECODE: '1' }) }) };
                                const uvBase = [locked ? '--locked' : '--frozen', '--no-active', '--project', NxWorkspace.relativize(cwd, root), ...selection, '--all-extras', '--no-default-groups', ...option('--group', group)] as const;
                                const prefix = ['uv', 'run', venv === undefined ? '--isolated' : '--exact', ...uvBase];
                                const noSyncPrefix = ['uv', 'run', '--no-sync', ...uvBase];
                                const sync = UndefinedOr.map(venv, (at) => ({
                                    key: `${root}\0${at}`,
                                    entry: {
                                        command: ['uv', 'sync', locked ? '--locked' : '--frozen', '--no-active', '--exact', '--compile-bytecode', '--project', '.', ...selection, '--all-extras', '--no-default-groups', ...option('--group', group)],
                                        cwd: root,
                                        env: { UV_PROJECT_ENVIRONMENT: at },
                                    },
                                }));
                                const globs = Array.cartesianWith(folders, matches, (at, file) => posix.join(escapeGlob(at), '**', file));
                                const ignored = Array.cartesianWith(folders, ignore, (at, file) => posix.join(escapeGlob(at), '**', file));
                                return {
                                    globs: [...globs, ...ignored],
                                    plan: (hits: ReadonlyMap<string, readonly string[]>, excluded: readonly string[]) => {
                                        const skipped = new Set(ignored.flatMap((pattern) => hits.get(pattern) ?? []));
                                        const outside = new Set(excluded);
                                        const args = [...command, ...list(folders.map((at) => NxWorkspace.relativize(cwd, at))), ...(scoped ? excluded.flatMap((at) => ['--exclude', `./${Glob.escape(posix.relative(member.root, at)).replaceAll(' ', globalThis.String.raw`\ `)}/`]) : [])];
                                        return globs.flatMap((pattern) => hits.get(pattern) ?? []).some((file) => !skipped.has(file) && (!scoped || outside.isDisjointFrom(new Set(NxWorkspace.ancestors(file)))))
                                            ? Option.some({
                                                  prefix,
                                                  sync,
                                                  entry: { command: [...prefix, ...args], cwd, env: entryEnv },
                                                  noSyncEntry: { command: [...noSyncPrefix, ...args], cwd, env: entryEnv },
                                                  inputs: [
                                                      ...Array.cartesianWith(scoped ? [cwd] : folders, inputGlobs, (at, pattern) => NxWorkspace.fileset(at, '**', pattern)),
                                                      ...exclusions,
                                                      ...(scoped ? outermostRoots([...otherRoots].filter((at) => NxWorkspace.isContained(posix.relative(member.root, at)))).map(excluding) : []),
                                                      ...Array.cartesianWith(
                                                          Array.dedupe([cwd, ...folders].flatMap(NxWorkspace.ancestorsOrSelf)).filter((at) => !otherRoots.has(at)),
                                                          configs,
                                                          NxWorkspace.fileset,
                                                      ),
                                                      ...variables.map((variable) => ({ env: variable })),
                                                      ...(locked ? locking : resolutionInputs),
                                                      ...importInputs,
                                                      ...(scoped && others.length > 0 ? [{ input: 'default', projects: Array.dedupe(others.map((other) => context.readProjectName(other.root, other.name))).toSorted() }] : []),
                                                      ...(resolves ? [`^${namedInput}`] : []),
                                                      ...(resolves && plugins.length > 0
                                                          ? [
                                                                { input: namedInput, projects: [...plugins] },
                                                                { input: namedInput, projects: [...plugins], dependencies: true },
                                                            ]
                                                          : []),
                                                      ...excluded.map(excluding),
                                                  ] satisfies NonNullable<TargetConfiguration['inputs']>,
                                                  help: Plugin.help(`uv run ${command.join(' ')} --help`),
                                              })
                                            : Option.none();
                                    },
                                };
                            });
                        const hosted =
                            files.has(posix.join(member.root, BLENDER_MANIFEST)) ||
                            reach([member.id])
                                .values()
                                .some((id) => id !== member.id && hosts.has(id));
                        const pytest = {
                            cwd: root,
                            folders: hosted ? [] : leaves,
                            inputGlobs: ['*'],
                            configs: [...Record.keys(PYTEST), 'conftest.py'],
                            variables: ['PYTEST_ADDOPTS', 'PYTEST_PLUGINS', 'PYTEST_DISABLE_PLUGIN_AUTOLOAD'],
                        };
                        const pytestCache = ['-o', `cache_dir=${posix.join('$NX_WORKSPACE_ROOT', cachePath('pytest'))}`];
                        const steps = Array.getSuccesses([
                            check(['ty', 'check', '--exclude-scripts'], {
                                cwd: root,
                                folders: owner ? [root, ...outermostRoots(projects.map(Struct.get('root')).filter((at) => !NxWorkspace.isContained(posix.relative(root, at))))] : [],
                                configs: ['ty.toml', MANIFEST],
                                inputGlobs: [...TYPED_SOURCES, MANIFEST, '.ignore', '.gitignore'],
                                variables: ['PYTHONPATH', 'TY_CONFIG_FILE', 'TY_UV', 'UV'],
                                locked: true,
                                scoped: true,
                            }),
                            check(['mypy'], {
                                list: (folders) => [...folders, ...python, '--cache-dir', cache('mypy')],
                                assignments: { MYPY_NUM_WORKERS: '0' },
                            }),
                            check(['refurb'], {
                                list: (folders) => [...option('--config-file', configuration('refurb')), ...python, ...folders, '--', '--cache-dir', cache('refurb'), '--follow-imports=silent'],
                                assignments: { MYPY_NUM_WORKERS: '0' },
                            }),
                            check(['vulture'], { list: (folders) => [...option('--config', configuration('vulture')), ...folders], matches: ['*.py'], inputGlobs: ['*.py'], configs: [MANIFEST], variables: [], resolves: false }),
                        ]);
                        const tasks = {
                            test: check(['pytest'], {
                                ...pytest,
                                list: (folders) => [...folders, ...pytestCache, ...folders.flatMap((at) => ['', '*'].map((nested) => `--ignore-glob=${posix.join(at.replaceAll(/[[?*]/gu, '[$&]'), nested, BENCHMARKS)}`))],
                                matches: patterns,
                                ignore: [BENCHMARKS],
                                select: (globs) => Result.orElse(environment('pytest', globs, 'test'), () => environment('pytest', globs)),
                            }),
                            bench: check(['pytest'], {
                                ...pytest,
                                matches: [BENCHMARKS],
                                select: (globs) => environment('pytest-benchmark', globs, 'bench'),
                            }),
                        };
                        return {
                            lock,
                            root: member.root,
                            generated: [...Array.fromNullishOr(environmentPath), ...Array.fromNullishOr(outputPath)],
                            globs: [...steps, ...Array.getSuccesses(Record.values(tasks))].flatMap(Struct.get('globs')),
                            define: (everyone: readonly { readonly lock: string; readonly root: string; readonly generated: readonly string[] }[], hits: ReadonlyMap<string, readonly string[]>) => {
                                const excluded = outermostRoots(
                                    [...everyone.flatMap((other) => (other.lock !== lock && !projects.some((sibling) => sibling.root === other.root) ? [other.root] : [])), ...configRoots.filter((at) => at !== root), ...everyone.flatMap(Struct.get('generated'))].filter(
                                        (at) => at !== member.root && NxWorkspace.isContained(posix.relative(member.root, at)),
                                    ),
                                );
                                const checked = Array.filterMap(steps, (step) => Result.fromOption(step.plan(hits, excluded), Function.constVoid));
                                const planned = Record.map(tasks, (task) =>
                                    task.pipe(
                                        Result.getSuccess,
                                        Option.flatMap((step) => step.plan(hits, excluded)),
                                    ),
                                );
                                const sharedSyncs = Record.filter(
                                    Array.groupBy(
                                        checked.flatMap((step) => Array.fromNullishOr(step.sync)),
                                        Struct.get('key'),
                                    ),
                                    (rows) => rows.length > 1,
                                );
                                const synced = new Set(Record.keys(sharedSyncs));
                                const syncCommands = Record.values(sharedSyncs).map((rows) => Array.headNonEmpty(rows).entry);
                                const checkerCommands = checked.map((step) => (step.sync !== undefined && synced.has(step.sync.key) ? step.noSyncEntry : step.entry));
                                const checkCommands =
                                    synced.size > 0
                                        ? [...(owner ? [{ command: ['uv', 'lock', '--check', '--project', '.'], cwd: member.root }] : []), ...syncCommands, ...(checkerCommands.length > 0 ? [{ executor: context.nxExecutor('run'), options: { commands: checkerCommands, parallel: true } }] : [])]
                                        : [...(owner ? [{ command: ['uv', 'lock', '--check', '--project', '.'], cwd: member.root }] : []), ...checkerCommands];
                                const checkInputs = [...(owner ? locking : []), ...checked.flatMap(Struct.get('inputs'))];
                                const cachePatterns = [
                                    ...leaves.map((leaf) => posix.join(Glob.escape(leaf), '**', '__pycache__')),
                                    ...(owner ? [Glob.escape(posix.join(member.root, '.venv'))] : []),
                                    ...(checked.length > 0 ? ['mypy', 'refurb'].map((tool) => Glob.escape(cachePath(tool))) : []),
                                    ...(Record.values(planned).some(Option.isSome) ? [Glob.escape(cachePath('pytest'))] : []),
                                    ...((checked.length > 0 || Record.values(planned).some(Option.isSome)) && environmentPath !== undefined ? [Glob.escape(environmentPath)] : []),
                                ];
                                const clean = {
                                    ...(member.root === shallowest && { commands: [Array.make('uv', '--project', '.', 'cache', 'prune')], cwd: member.root }),
                                    ...(cachePatterns.length > 0 && { cachePatterns }),
                                };
                                const linked = Array.dedupe(
                                    extras(member.id)
                                        .flatMap(dependencies)
                                        .flatMap((id) => Array.fromNullishOr(locals[id])),
                                )
                                    .filter((at) => at !== member.root && everyone.some((other) => other.root === at))
                                    .map(NxWorkspace.projectAt);
                                const committed = NxWorkspace.benchmarkPaths(member, context);
                                const timeoutPlugin = Option.exists(pytestSettings, (settings) => settings.timeout !== undefined);
                                return {
                                    ...(member.named && { name: member.name }),
                                    ...(Option.isSome(planned.bench) && { tags: ['bench:headless'] }),
                                    ...(versioned && { release: { version: { versionActionsOptions: { lock } } } }),
                                    ...(linked.length > 0 && { implicitDependencies: linked }),
                                    ...(Struct.keys(clean).length > 0 && { clean }),
                                    targets: [
                                        checkCommands.length === 0
                                            ? undefined
                                            : {
                                                  verb: 'check',
                                                  ...(member.root === '.' ? { tool: 'python' } : { merge: true }),
                                                  target: {
                                                      executor: context.nxExecutor('run'),
                                                      cache: true,
                                                      options: { commands: checkCommands, parallel: synced.size === 0 },
                                                      inputs: Array.dedupe(checkInputs),
                                                      metadata: {
                                                          help: Array.head(checked).pipe(
                                                              Option.map(Struct.get('help')),
                                                              Option.getOrElse(() => Plugin.help('uv lock --help', '--offline')),
                                                          ),
                                                      },
                                                  } satisfies TargetConfiguration,
                                              },
                                        owner ? context.upgrade({ options: { cwd: member.root, commands: [{ apply: ['uv', 'lock', '--upgrade', '--project', '.'], preview: ['uv', 'lock', '--upgrade', '--project', '.', '--dry-run'] }] }, inputs: locking, help: 'uv lock --help' }) : undefined,
                                        packaged
                                            ? {
                                                  verb: 'build',
                                                  release: versioned,
                                                  target: {
                                                      executor: 'nx:run-commands',
                                                      cache: true,
                                                      options: { command: ['uv', 'build', '--project', '.', '--package', member.name, '--no-sources', ...Array.fromNullishOr(outputPath).flatMap((at) => ['--out-dir', posix.relative(root, at), '--clear', '--no-create-gitignore'])], cwd: root },
                                                      inputs: [...projectFiles, NxWorkspace.fileset(root, MANIFEST), ...resolutionInputs],
                                                      outputs: outputPath === undefined ? [`${distribution}.tar.gz`, `${distribution}-*.whl`, '.gitignore'].map((file) => NxWorkspace.fileset(folder, file)) : [NxWorkspace.fileset(outputPath)],
                                                      metadata: { help: Plugin.help('uv build --help', '--wheel') },
                                                  } satisfies TargetConfiguration,
                                              }
                                            : undefined,
                                        packaged && (!Record.isEmptyRecord(scripts) || !Record.isEmptyRecord(guiScripts))
                                            ? {
                                                  verb: 'install',
                                                  target: {
                                                      executor: context.executor('install'),
                                                      options: { cwd: root, distribution: member.name, ...(range !== undefined && { python: range }), local: localNames(reach([member.id])).filter((name) => name !== member.name) },
                                                      inputs: [...projectFiles, ...resolutionInputs],
                                                      metadata: { description: 'Installs the member scripts at the versions uv.lock pins', help: Plugin.help('uv tool install --help', '--editable') },
                                                  } satisfies TargetConfiguration,
                                              }
                                            : undefined,
                                        versioned && !dynamic.includes('classifiers') && !classifiers.some((classifier) => classifier.startsWith('Private ::'))
                                            ? context.publish({
                                                  dependsOn: [context.targetName('build')],
                                                  files: ['**/*.whl', '**/*.tar.gz'],
                                                  options: {
                                                      commands: [`${['uv', '--project', root, 'publish', ...publishIndex].map(quoteShellArg).join(' ')} {args.file}`],
                                                      preview: [`${['uv', '--project', root, 'publish', '--dry-run', ...publishIndex].map(quoteShellArg).join(' ')} {args.file}`],
                                                      credentials: ['ACTIONS_ID_TOKEN_REQUEST_URL'],
                                                  },
                                                  help: 'uv publish --help',
                                              })
                                            : undefined,
                                        planned.test.pipe(
                                            Option.map((task) => ({
                                                verb: 'test',
                                                target: { executor: 'nx:run-commands', cache: true, options: task.entry, inputs: Array.dedupe(task.inputs), metadata: { help: task.help } } satisfies TargetConfiguration,
                                            })),
                                            Option.getOrUndefined,
                                        ),
                                        planned.bench.pipe(
                                            Option.map((task) => ({
                                                verb: 'bench',
                                                target: {
                                                    executor: context.executor('bench'),
                                                    cache: false,
                                                    parallelism: false,
                                                    options: {
                                                        cwd: task.entry.cwd,
                                                        uvArgs: task.prefix,
                                                        targets: leaves.map((at) => NxWorkspace.relativize(task.entry.cwd, at)),
                                                        cacheDir: cachePath('pytest'),
                                                        ...(timeoutPlugin && { timeoutPlugin }),
                                                        env: task.entry.env,
                                                        outputDir: resolvePath(context.options.benchmarkPath) ?? posix.join('.artifacts/pytest-benchmark', member.name),
                                                        ...committed,
                                                        suite: member.name,
                                                    },
                                                    configurations: {
                                                        ...(committed.baselinesDir !== undefined && { update: { updateBaseline: true } }),
                                                        smoke: { mode: 'smoke' },
                                                        memory: { mode: 'memory' },
                                                    },
                                                    inputs: Array.dedupe(task.inputs),
                                                    metadata: { help: task.help },
                                                } satisfies TargetConfiguration,
                                            })),
                                            Option.getOrUndefined,
                                        ),
                                    ].filter(Predicate.isNotUndefined),
                                };
                            },
                        };
                    }),
                };
            }, Effect.result),
            { concurrency: 'unbounded' },
        );
        const members = Array.getSuccesses(loaded).flatMap(Struct.get('members'));
        const planned = members.filter((member) => missed.includes(member.lock));
        const globs = Array.dedupe(planned.flatMap(Struct.get('globs')));
        const hits = new Map(Iterator.zip([globs, globs.length === 0 ? [] : yield* context.glob(globs)]));
        const byLock = new Map(Array.zip(context.configFiles, loaded));
        return (lock: string) =>
            UndefinedOr.map(byLock.get(lock), (result) =>
                result.pipe(
                    Result.map(({ sources, environment, warnings, members: owned }) => ({
                        projects: Record.fromEntries(owned.map((member) => [member.root, member.define(members, hits)] as const)),
                        sources,
                        listings: owned.flatMap(Struct.get('globs')),
                        environment,
                        executables: ['uv'],
                        warnings,
                    })),
                    Effect.fromResult,
                ),
            );
    }),
});

if (import.meta.main) {
    const links = argv.slice(2).flatMap((path) => {
        const root = lstatSync(path, { throwIfNoEntry: false });
        using directory = root?.isDirectory() === true ? opendirSync(path, { recursive: true }) : undefined;
        return root?.isSymbolicLink() === true
            ? [path]
            : Iterator.from(
                  Iterable.takeWhile(
                      Iterable.makeBy(() => directory?.readSync()),
                      Predicate.isNotNullish,
                  ),
              )
                  .filter((entry) => entry.isSymbolicLink())
                  .map((entry) => join(entry.parentPath, entry.name))
                  .toArray();
    });
    process.stdout.write(hashObject(links.toSorted().map((path) => [path, readlinkSync(path)])));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
