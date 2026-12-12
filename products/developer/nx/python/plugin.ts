import { basename, join, posix, resolve } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { Plugin } from '@rasm/nx/plugin';
import { paths } from '@rasm/nx/workspace/paths';
import { inc, major, minor, minSatisfying, RANGE_PATTERN } from '@renovatebot/pep440';
import { Array, Config, Effect, FileSystem, Function, Glob, Graph, identity, Option, Order, Predicate, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';
import { BENCHMARK_ENVIRONMENT } from '#/benchmark-environment';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'pyproject.toml';
const BLENDER_MANIFEST = 'blender_manifest.toml';
const PYTEST = { 'pytest.toml': [], '.pytest.toml': [], 'pytest.ini': [], '.pytest.ini': [], [MANIFEST]: ['tool', 'pytest'], 'tox.ini': ['pytest'], 'setup.cfg': ['tool:pytest'] } as const;
const CLAUSES = new RegExp(RANGE_PATTERN, 'giu');
const STUBS = '*.pyi';
const PYTHON: readonly string[] = ['*.py', STUBS];
const BENCHMARKS = 'bench_*.py';
const UV_VERSION = { runtime: 'uv --color never --project . self version --short' } as const;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        ...Struct.Record(['outputPath', 'environmentPath', 'benchmarkPath', 'baselinesPath', 'ledgerPath'], Schema.optionalKey(Schema.NonEmptyString)),
        skipPytest: Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey),
    }),
) {}

class ProjectManifest extends Schema.Opaque<ProjectManifest>()(
    Schema.Struct({
        version: Schema.String,
        'requires-python': Schema.String,
        classifiers: Schema.Array(Schema.String),
        dynamic: Schema.Array(Schema.String),
        scripts: Schema.Record(Schema.String, Schema.String),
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
                sdist: Schema.optionalKey(Schema.Unknown),
                wheels: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey),
                dependencies: Schema.Array(Schema.Struct({ id: Schema.String })),
                dependency_groups: Links,
                optional_dependencies: Links,
            }),
        ),
    }),
) {}

const MetadataJson = Schema.fromJsonString(Metadata);

// --- [OPERATIONS] ----------------------------------------------------------------------

const outermostRoots = (roots: readonly string[]) => {
    const distinct = new Set(roots);
    return distinct
        .values()
        .filter((at) => distinct.isDisjointFrom(new Set(paths.ancestors(at))))
        .toArray();
};

const option = (name: string, value: string | undefined): readonly string[] => Array.fromNullishOr(value).flatMap((held) => [name, held]);
const excluding = (at: string) => `!${paths.fileset(at, '**', '*')}`;

const buildDependencyGraph = (resolution: Metadata['resolution'], follow: Predicate.Predicate<string> = Function.constTrue) => {
    const ids = Record.keys(resolution);
    const indices = new Map(ids.map((id, index) => [id, index] as const));
    const graph = Graph.fromSnapshot({
        type: 'directed',
        nodes: ids.map((data, index) => ({ index, data })),
        edges: indices
            .entries()
            .filter(([id]) => follow(id))
            .flatMap(([id, source]) => (resolution[id]?.dependencies ?? []).flatMap((dependency) => Array.fromNullishOr(indices.get(dependency.id)).map((target) => ({ source, target, data: undefined }))))
            .map((edge, index) => ({ ...edge, index }))
            .toArray(),
    });
    return (starts: readonly string[]): ReadonlySet<string> => {
        const roots = starts.flatMap((id) => Array.fromNullishOr(indices.get(id)));
        return roots.length === 0 ? new Set(starts) : new Set(graph.pipe(Graph.dfs({ start: roots }), Graph.values));
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/uv.lock',
    options: Options,
    technology: 'python',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const [fs, { run }, { Ini, Toml }] = yield* Effect.all([FileSystem.FileSystem, Effect.promise(() => import('@rasm/process/child/run')), Effect.promise(() => import('effect/encoding'))]);
        const stated = yield* Config.option(Config.String('PIXI_WORKSPACE_MANIFEST').pipe(Config.orElse(() => Config.String('PIXI_PROJECT_MANIFEST')))).pipe(Effect.map(Option.filter(String.isNonEmpty)), Effect.map(Option.map((manifest) => context.relativize(resolve(context.workspaceRoot, manifest)))));
        const candidates = Option.match(stated, {
            onNone: () => [
                { lock: '.config/pixi.lock', manifests: Array.make('.config/pixi.toml') },
                { lock: 'pixi.lock', manifests: Array.make('pixi.toml', MANIFEST) },
            ],
            onSome: (manifest) => [{ lock: posix.join(posix.dirname(manifest), 'pixi.lock'), manifests: Array.make(manifest) }],
        });
        const probed = yield* context.glob(candidates.flatMap(({ lock, manifests }) => [lock, ...manifests]).map(escapeGlob));
        const found = new Set(probed.flat());
        const pixi = Array.findFirst(candidates, ({ lock }) => found.has(lock)).pipe(Option.map(({ lock, manifests }) => ({ lock, manifest: manifests.find((at) => found.has(at)) ?? manifests[0] })));
        const skippedPytest = (context.options.skipPytest ?? []).map((pattern) => Glob.make(pattern, { dot: true }));
        const configRoots = context.configFiles.map(posix.dirname);
        const [shallowest = '.'] = Array.sortWith(configRoots, (at) => paths.ancestors(at).length, Order.Number);
        const loaded = yield* Effect.forEach(
            context.configFiles,
            Effect.fnUntraced(function* (lock: string) {
                const uv = ['uv', '--color', 'never', 'workspace'] as const;
                const lockFolder = join(context.workspaceRoot, posix.dirname(lock));
                const reply = yield* Effect.result(run([...uv, 'metadata', '--project', '.', '--frozen', '--preview-features', 'workspace-metadata', '--output-version', 'preview', '--quiet'], { cwd: lockFolder, env: { UV_PROJECT_ENVIRONMENT: posix.join(posix.basename(lock), 'environment') } }));
                const metadata = yield* Result.match(reply, {
                    onSuccess: ({ stdout }) => Schema.decodeEffect(MetadataJson)(stdout),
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
                    escapeGlob(lock),
                    '**/uv.lock',
                    ...Option.match(pixi, { onNone: () => candidates.map(Struct.get('lock')), onSome: (held) => [held.lock, held.manifest] }).map(escapeGlob),
                    ...[...Array.cartesianWith(Array.dedupe([...roots, ...Record.values(locals)].flatMap(paths.ancestorsOrSelf)), Record.keys(PYTEST), posix.join), ...Array.cartesianWith(roots, ['project.json', 'package.json', BLENDER_MANIFEST, '__init__.py'], posix.join)].map(escapeGlob),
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
                const project = (id: string) =>
                    Record.get(locals, id).pipe(
                        Option.flatMap((at) => Schema.decodeUnknownOption(ProjectManifest)(read(posix.join(at, MANIFEST), ['project']))),
                        Option.getOrUndefined,
                    );
                const dependencies = (id: string) => (resolution[id]?.dependencies ?? []).map(Struct.get('id'));
                const extras = (id: string) => [id, ...(resolution[id]?.optional_dependencies ?? []).map(Struct.get('id'))];
                const names = (ids: Iterable<string>) => Array.dedupe(Iterator.from(ids).flatMap((id) => Record.get(locals, id).pipe(Option.zipWith(Option.fromUndefinedOr(resolution[id]?.name), context.readProjectName), Option.toArray))).toSorted();
                const reach = buildDependencyGraph(resolution);
                const owned = new Set([...Record.keys(locals), ...Record.values(resolution).flatMap(({ dependency_groups = [], optional_dependencies = [] }) => [...dependency_groups, ...optional_dependencies].map(Struct.get('id')))]);
                const reachDeclared = buildDependencyGraph(resolution, (id) => owned.has(id));
                const shared = projects.filter((member) => member.root === root).flatMap((member) => resolution[member.id]?.dependency_groups ?? []);
                const manifestInputs = tables
                    .keys()
                    .filter((at) => posix.basename(at) === MANIFEST)
                    .map((file) => paths.fileset(file))
                    .toArray();
                const leafRoots = members.map(Struct.get('root')).filter((at) => !projects.some((other) => other.root !== at && paths.ancestorsOrSelf(other.root).includes(at)));
                const publishIndex = option('--index', Option.getOrElse(Schema.decodeUnknownOption(Indexes)(read(posix.join(root, MANIFEST), ['tool', 'uv', 'index'])), Array.empty<Indexes[number]>).find((row) => row['publish-url'] !== undefined)?.name);
                return {
                    sources,
                    warnings: reply.pipe(Result.getFailure, Option.toArray).map(({ message }) => `no checker, test, or build target from ${lock}, uv lock rewrites it: ${message}`),
                    members: projects.map((member) => {
                        const { dependency_groups: own = [], source, version = '*' } = { ...resolution[member.id] };
                        const owner = member.root === root;
                        const ancestors = paths.ancestorsOrSelf(member.root);
                        const entryIds = [member.id, ...(owner ? members.map(Struct.get('id')) : [])].flatMap(extras);
                        const declaredClosure = reachDeclared(entryIds);
                        const pytestSettings = Array.findFirst(Array.cartesian(ancestors, Record.toEntries(PYTEST)), ([at, [file, keys]]) => Schema.decodeUnknownOption(Settings)(read(posix.join(at, file), keys)));
                        const patterns = pytestSettings.pipe(
                            Option.flatMapNullishOr((settings) => settings.python_files ?? settings.ini_options?.python_files ?? settings.pytest?.python_files),
                            Option.match({ onNone: () => ['test_*.py', '*_test.py'], onSome: (held) => (Predicate.isString(held) ? held.split(/\s+/u).filter(String.isNonEmpty) : held) }),
                        );
                        const { classifiers = [], dynamic = [], scripts = {}, version: declared, 'requires-python': range } = project(member.id) ?? {};
                        const packaged = source?.editable !== undefined;
                        const versioned = packaged && declared !== undefined && !dynamic.includes('version');
                        const resolvePath = (template: string | undefined) => UndefinedOr.map(template, (at) => context.resolveOutput(at, member.root, member.name));
                        const outputPath = resolvePath(context.options.outputPath);
                        const environmentPath = resolvePath(context.options.environmentPath);
                        const base = files.has(posix.join(member.root, '__init__.py')) ? posix.dirname(member.root) : member.root;
                        const folder = outputPath ?? posix.join(root, 'dist');
                        const distribution = `${member.name.replaceAll('-', '_')}-${version}`;
                        const exclusions = [folder, ...Array.fromNullishOr(environmentPath)].filter((at) => paths.ancestorsOrSelf(at).includes(member.root)).map(excluding);
                        const projectFiles = [posix.join('{projectRoot}', '**', '*'), ...exclusions];
                        const settingInputs = ['.python-version', '.python-versions', 'uv.toml'].map((file) => paths.fileset(root, file));
                        const pixiInputs = reach(entryIds)
                            .values()
                            .some((id) => Predicate.isNotNullish(resolution[id]?.sdist) && (resolution[id].wheels?.length ?? 0) === 0)
                            ? Option.toArray(pixi).map((workspace) => paths.fileset(workspace.lock))
                            : [];
                        const resolutionInputs = [...settingInputs, paths.fileset(lock), ...pixiInputs];
                        const locking = [...manifestInputs, ...resolutionInputs];
                        const bounds = Array.fromNullishOr(range)
                            .flatMap((specifier) => specifier.matchAll(CLAUSES).toArray())
                            .flatMap(({ groups }) => Array.fromNullishOr(groups?.['version']))
                            .flatMap((bound) => [bound, ...Array.fromNullishOr(inc(bound, 'patch')), ...Array.fromNullishOr(inc(bound, 'minor'))]);
                        const python = Array.fromNullishOr(range)
                            .flatMap((specifier) => Array.fromNullishOr(minSatisfying(bounds, specifier)))
                            .flatMap((lowest) => ['--python-version', `${major(lowest)}.${minor(lowest)}`]);
                        const cache = (tool: string) => UndefinedOr.map(environmentPath, (at) => posix.relative(base, posix.join(at, `.${tool}_cache`)));
                        const configuration = (tool: string) =>
                            UndefinedOr.map(
                                ancestors.map((at) => posix.join(at, MANIFEST)).find((file) => read(file, ['tool', tool]) !== undefined),
                                (file) => posix.relative(base, file),
                            );
                        const leaves = leafRoots.filter((leaf) => leaf === member.root);
                        const others = projects.filter((other) => owner && other.root !== member.root);
                        const otherRoots = new Set(others.map(Struct.get('root')));
                        const namedInput = context.input(member.root);
                        const nxName = context.readProjectName(member.root, member.name);
                        const rootPixi = Option.filter(pixi, () => member.root === '.');
                        const environment = (tool: string, matches: readonly string[], groupName?: string) => {
                            const providers = new Set(Record.keys(Record.filter(resolution, (row, id) => row.name === tool && !(id in locals))));
                            const included = !declaredClosure.isDisjointFrom(providers);
                            const eligible = [...own, ...shared].filter((candidate) => (groupName === undefined ? candidate.name !== 'bench' : candidate.name === groupName));
                            const group = eligible.find((candidate) => !providers.isDisjointFrom(new Set(dependencies(candidate.id)))) ?? (included && groupName === undefined ? [] : eligible).find((candidate) => !reachDeclared([candidate.id]).isDisjointFrom(providers));
                            const shadowed = own.some((row) => row.name === group?.name && row.id !== group.id);
                            const loads = Array.some<string>((kind) => !kind.endsWith('.plugins') || kind === `${tool}.plugins`);
                            const plugins = Array.fromNullishOr(group)
                                .flatMap((held) => dependencies(held.id))
                                .filter((id) => {
                                    const declaring = project(id);
                                    return (matches.includes(STUBS) || !(declaring?.classifiers ?? []).includes('Typing :: Stubs Only')) && Array.match(Record.keys(declaring?.['entry-points'] ?? {}), { onEmpty: Function.constTrue, onNonEmpty: loads });
                                });
                            return Result.fromNullishOr((groupName === undefined && included) || group !== undefined ? { group: group?.name, selection: owner || shadowed ? ['--all-packages'] : ['--package', member.name], plugins: names(plugins).filter((name) => name !== nxName) } : undefined, Function.constVoid);
                        };
                        const check = (
                            command: Array.NonEmptyReadonlyArray<string>,
                            {
                                cwd = base,
                                folders = leaves,
                                list = identity<readonly string[]>,
                                matches = PYTHON,
                                ignore = Array.empty<string>(),
                                inputGlobs = PYTHON,
                                configs = ['mypy.ini', '.mypy.ini', MANIFEST, 'setup.cfg'],
                                variables = ['MYPYPATH'],
                                resolves = true,
                                locked = false,
                                scoped = false,
                                select = (globs: readonly string[]) => environment(Array.headNonEmpty(command), globs),
                                cacheable = true,
                            } = {},
                        ) =>
                            Result.gen(function* () {
                                yield* Result.liftPredicate(folders, Array.isReadonlyArrayNonEmpty, Function.constVoid);
                                const { group, selection, plugins } = yield* select(matches);
                                const venv = UndefinedOr.map(environmentPath, (at) => posix.join(at, group ?? '.venv'));
                                const entryEnv = { ...(scoped && { UV_LOCKED: 'true' }), ...(venv !== undefined && { UV_PROJECT_ENVIRONMENT: posix.relative(root, venv) }) };
                                const globs = Array.cartesianWith(folders, matches, (at, file) => posix.join(escapeGlob(at), '**', file));
                                const ignored = Array.cartesianWith(folders, ignore, (at, file) => posix.join(escapeGlob(at), '**', file));
                                return {
                                    globs: [...globs, ...ignored],
                                    plan: (hits: ReadonlyMap<string, readonly string[]>, excluded: readonly string[]) => {
                                        const skipped = new Set(ignored.flatMap((pattern) => hits.get(pattern) ?? []));
                                        const outside = new Set(excluded);
                                        return globs.flatMap((pattern) => hits.get(pattern) ?? []).some((file) => !skipped.has(file) && (!scoped || outside.isDisjointFrom(new Set(paths.ancestors(file)))))
                                            ? Option.some({
                                                  entry: {
                                                      command: [
                                                          'uv',
                                                          'run',
                                                          locked ? '--locked' : '--frozen',
                                                          '--no-active',
                                                          venv === undefined ? '--isolated' : '--exact',
                                                          '--project',
                                                          paths.relativize(cwd, root),
                                                          ...selection,
                                                          '--all-extras',
                                                          '--no-default-groups',
                                                          ...option('--group', group),
                                                          ...command,
                                                          ...list(folders.map((at) => paths.relativize(cwd, at))),
                                                          ...(scoped ? excluded.flatMap((at) => ['--exclude', `./${Glob.escape(posix.relative(member.root, at)).replaceAll(' ', globalThis.String.raw`\ `)}/`]) : []),
                                                      ],
                                                      cwd,
                                                      ...(Struct.keys(entryEnv).length > 0 && { env: entryEnv }),
                                                  },
                                                  inputs: [
                                                      ...Array.cartesianWith(scoped ? [cwd] : folders, inputGlobs, (at, pattern) => paths.fileset(at, '**', pattern)),
                                                      ...exclusions,
                                                      ...(scoped ? outermostRoots([...otherRoots].filter((at) => paths.isContained(posix.relative(member.root, at)))).map(excluding) : []),
                                                      ...Array.cartesianWith(
                                                          Array.dedupe([cwd, ...folders].flatMap(paths.ancestorsOrSelf)).filter((at) => !otherRoots.has(at)),
                                                          configs,
                                                          paths.fileset,
                                                      ),
                                                      ...variables.map((variable) => ({ env: variable })),
                                                      { runtime: ['uv', '--color', 'never', 'python', 'find', '--show-version', '--project', root].map(quoteShellArg).join(' ') },
                                                      UV_VERSION,
                                                      ...(locked ? locking : resolutionInputs),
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
                                                  help: { command: `uv run ${command.join(' ')} --help`, example: {} },
                                                  cacheable,
                                              })
                                            : Option.none();
                                    },
                                };
                            });
                        const hosted = skippedPytest.some((pattern) => Glob.match(pattern, member.root)) || files.has(posix.join(member.root, BLENDER_MANIFEST));
                        const pytest = {
                            cwd: root,
                            folders: hosted ? [] : leaves,
                            inputGlobs: ['*'],
                            configs: [...Record.keys(PYTEST), 'conftest.py'],
                            variables: ['PYTEST_ADDOPTS', 'PYTEST_PLUGINS', 'PYTEST_DISABLE_PLUGIN_AUTOLOAD'],
                            locked: true,
                        };
                        const pytestCache = option(
                            '-o',
                            UndefinedOr.map(environmentPath, (at) => `cache_dir=${posix.join('$NX_WORKSPACE_ROOT', at, '.pytest_cache')}`),
                        );
                        const steps = Array.getSuccesses([
                            check(['ty', 'check', '--error-on-warning', '--exclude-scripts'], {
                                cwd: root,
                                folders: owner ? [root, ...outermostRoots(projects.map(Struct.get('root')).filter((at) => !paths.isContained(posix.relative(root, at))))] : [],
                                configs: ['ty.toml', MANIFEST],
                                inputGlobs: [...PYTHON, MANIFEST, '.ignore', '.gitignore'],
                                variables: ['TY_UV', 'TY_CONFIG_FILE'],
                                locked: true,
                                scoped: true,
                            }),
                            check(['mypy'], { list: (folders) => [...folders, ...python, ...option('--cache-dir', cache('mypy'))] }),
                            check(['refurb'], { list: (folders) => [...option('--config-file', configuration('refurb')), ...python, ...folders, ...Array.fromNullishOr(cache('refurb')).flatMap((at) => ['--', '--cache-dir', at])] }),
                            check(['vulture'], { list: (folders) => [...option('--config', configuration('vulture')), ...folders], matches: ['*.py'], inputGlobs: ['*.py'], configs: [MANIFEST], variables: [], resolves: false }),
                        ]);
                        const tasks = Record.getSuccesses({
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
                                cacheable: false,
                            }),
                        });
                        return {
                            lock,
                            root: member.root,
                            generated: [...Array.fromNullishOr(environmentPath), ...Array.fromNullishOr(outputPath)],
                            globs: [...steps, ...Record.values(tasks)].flatMap(Struct.get('globs')),
                            define: (everyone: readonly { readonly lock: string; readonly root: string; readonly generated: readonly string[] }[], hits: ReadonlyMap<string, readonly string[]>) => {
                                const excluded = outermostRoots(
                                    [...everyone.filter((other) => other.lock !== lock && !projects.some((sibling) => sibling.root === other.root)).map(Struct.get('root')), ...configRoots.filter((at) => at !== root), ...everyone.flatMap(Struct.get('generated'))].filter(
                                        (at) => at !== member.root && paths.isContained(posix.relative(member.root, at)),
                                    ),
                                );
                                const checked = Array.getSomes(steps.map((step) => step.plan(hits, excluded)));
                                const planned = Record.getSomes(Record.map(tasks, (task) => task.plan(hits, excluded)));
                                const checkSteps = [...(owner ? [{ entry: { command: ['uv', 'lock', '--check', '--project', '.'], cwd: member.root }, inputs: [...locking, UV_VERSION, { env: 'UV_PREVIEW_FEATURES' }] }] : []), ...checked];
                                const cachePatterns = [
                                    ...leaves.map((leaf) => posix.join(Glob.escape(leaf), '**', '__pycache__')),
                                    ...(owner ? [Glob.escape(posix.join(member.root, '.venv'))] : []),
                                    ...(checked.length + Struct.keys(planned).length > 0 && environmentPath !== undefined ? [Glob.escape(environmentPath)] : []),
                                ];
                                const clean = {
                                    ...(member.root === shallowest && { commands: [Array.make('uv', '--project', '.', 'cache', 'prune')], cwd: member.root }),
                                    ...(Option.isSome(rootPixi) && { cacheCommands: [Array.make('pixi', 'clean', '--manifest-path', rootPixi.value.manifest)] }),
                                    ...(cachePatterns.length > 0 && { cachePatterns }),
                                };
                                const linked = Array.dedupe(
                                    extras(member.id)
                                        .flatMap(dependencies)
                                        .flatMap((id) => Array.fromNullishOr(locals[id])),
                                )
                                    .filter((at) => at !== member.root && everyone.some((other) => other.root === at))
                                    .map(paths.projectAt);
                                const benchmarkRoot = paths.ancestorsOrSelf(member.root).find((at) => posix.basename(at) === 'benchmarks');
                                const baselinesDir = resolvePath(context.options.baselinesPath) ?? UndefinedOr.map(benchmarkRoot, (at) => posix.join(at, 'baselines', 'python'));
                                const ledgerPath = resolvePath(context.options.ledgerPath) ?? UndefinedOr.map(benchmarkRoot, (at) => posix.join(at, 'ledger', 'decision.tsv'));
                                const timeoutPlugin = Option.exists(pytestSettings, (settings) => (settings.timeout ?? settings.ini_options?.timeout ?? settings.pytest?.timeout) !== undefined);
                                return {
                                    ...(member.named && { name: member.name }),
                                    ...(Option.isSome(rootPixi) && { metadata: { technologies: ['python', 'pixi'] } }),
                                    ...('bench' in planned && { tags: ['bench:headless'] }),
                                    ...(versioned && { release: { version: { versionActionsOptions: { lock } } } }),
                                    ...(linked.length > 0 && { implicitDependencies: linked }),
                                    ...(Struct.keys(clean).length > 0 && { clean }),
                                    targets: [
                                        ...(checkSteps.length === 0
                                            ? []
                                            : [
                                                  {
                                                      verb: 'check',
                                                      ...(member.root === '.' ? { tool: 'python' } : { merge: true }),
                                                      target: {
                                                          executor: context.nxExecutor('run'),
                                                          cache: true,
                                                          options: { commands: checkSteps.map(Struct.get('entry')), parallel: true },
                                                          inputs: Array.dedupe(checkSteps.flatMap(Struct.get('inputs'))),
                                                          metadata: { help: Option.match(Array.head(checked), { onNone: () => ({ command: 'uv lock --help', example: { args: ['--offline'] } }), onSome: Struct.get('help') }) },
                                                      } satisfies TargetConfiguration,
                                                  },
                                              ]),
                                        ...(owner ? [context.upgrade('uv', { options: { cwd: member.root, commands: [{ apply: ['uv', 'lock', '--upgrade', '--project', '.'], preview: ['uv', 'lock', '--upgrade', '--project', '.', '--dry-run'] }] }, inputs: locking, help: 'uv lock --help' })] : []),
                                        ...Option.toArray(rootPixi).map((workspace) =>
                                            context.upgrade('pixi', {
                                                technology: 'pixi',
                                                options: { cwd: '.', commands: [{ apply: ['pixi', 'update', '--manifest-path', workspace.manifest], preview: ['pixi', 'update', '--manifest-path', workspace.manifest, '--dry-run'] }] },
                                                inputs: [paths.fileset(workspace.manifest), paths.fileset(workspace.lock)],
                                                description: 'Moves Pixi packages to the newest release their requirement allows',
                                                help: 'pixi update --help',
                                            }),
                                        ),
                                        ...(packaged
                                            ? [
                                                  {
                                                      verb: 'build',
                                                      release: versioned,
                                                      target: {
                                                          executor: 'nx:run-commands',
                                                          cache: true,
                                                          options: { command: ['uv', 'build', '--project', '.', '--package', member.name, '--no-sources', ...Array.fromNullishOr(outputPath).flatMap((at) => ['--out-dir', posix.relative(root, at), '--clear', '--no-create-gitignore'])], cwd: root },
                                                          inputs: [...projectFiles, paths.fileset(root, MANIFEST), ...settingInputs, ...pixiInputs, UV_VERSION],
                                                          outputs: outputPath === undefined ? [`${distribution}.tar.gz`, `${distribution}-*.whl`, '.gitignore'].map((file) => paths.fileset(folder, file)) : [paths.fileset(outputPath)],
                                                          metadata: { help: { command: 'uv build --help', example: { args: ['--wheel'] } } },
                                                      } satisfies TargetConfiguration,
                                                  },
                                              ]
                                            : []),
                                        ...(packaged && !Record.isEmptyRecord(scripts)
                                            ? [
                                                  {
                                                      verb: 'install',
                                                      target: {
                                                          command: `${['uv', '--color', 'never', 'export', '--project', paths.relativize(member.root, root), '--locked', '--package', member.name, '--no-default-groups', '--no-emit-local', '--no-hashes', '--quiet'].map(quoteShellArg).join(' ')} | ${['uv', '--project', '.', 'tool', 'install', '--constraints', '-', ...names(reach([member.id])).flatMap((local) => ['--reinstall-package', local]), ...option('--python', range), '.'].map(quoteShellArg).join(' ')}`,
                                                          options: { cwd: member.root },
                                                          inputs: [...projectFiles, ...resolutionInputs],
                                                          metadata: { description: 'Installs the member scripts at the versions uv.lock pins', help: { command: 'uv tool install --help', example: { args: ['--editable'] } } },
                                                      } satisfies TargetConfiguration,
                                                  },
                                              ]
                                            : []),
                                        ...(versioned && !dynamic.includes('classifiers') && !classifiers.some((classifier) => classifier.startsWith('Private ::'))
                                            ? [
                                                  context.publish({
                                                      dependsOn: [context.targetName('build')],
                                                      files: ['**/*.whl', '**/*.tar.gz'],
                                                      options: {
                                                          commands: [`${['uv', '--project', root, 'publish', ...publishIndex].map(quoteShellArg).join(' ')} {args.file}`],
                                                          preview: [`${['uv', '--project', root, 'publish', '--dry-run', ...publishIndex].map(quoteShellArg).join(' ')} {args.file}`],
                                                          credentials: ['ACTIONS_ID_TOKEN_REQUEST_URL'],
                                                      },
                                                      help: 'uv publish --help',
                                                  }),
                                              ]
                                            : []),
                                        ...Record.toEntries(planned).map(([verb, task]) =>
                                            verb === 'bench'
                                                ? {
                                                      verb,
                                                      standalone: true,
                                                      target: {
                                                          executor: context.executor('bench'),
                                                          cache: false,
                                                          parallelism: false,
                                                          options: {
                                                              cwd: task.entry.cwd,
                                                              uvArgs: Array.takeWhile(task.entry.command, (arg) => arg !== 'pytest'),
                                                              targets: leaves.map((at) => paths.relativize(task.entry.cwd, at)),
                                                              ...(environmentPath !== undefined && { cacheDir: posix.join(environmentPath, '.pytest_cache') }),
                                                              ...(timeoutPlugin && { timeoutPlugin }),
                                                              env: { ...task.entry.env, ...BENCHMARK_ENVIRONMENT },
                                                              outputDir: resolvePath(context.options.benchmarkPath) ?? posix.join(root, '.benchmarks', member.name),
                                                              ...(baselinesDir !== undefined && { baselinesDir }),
                                                              ...(ledgerPath !== undefined && { ledgerPath }),
                                                              suite: member.name,
                                                          },
                                                          configurations: {
                                                              ...(baselinesDir !== undefined && { update: { updateBaseline: true } }),
                                                              smoke: { mode: 'smoke' },
                                                              memory: { mode: 'memory' },
                                                          },
                                                          inputs: Array.dedupe(task.inputs),
                                                          metadata: { help: task.help },
                                                      } satisfies TargetConfiguration,
                                                  }
                                                : {
                                                      verb,
                                                      target: { executor: 'nx:run-commands', cache: task.cacheable, options: task.entry, inputs: Array.dedupe(task.inputs), metadata: { help: task.help } } satisfies TargetConfiguration,
                                                  },
                                        ),
                                    ],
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
                    Result.map(({ sources, warnings }) => ({
                        projects: Record.fromEntries(planned.filter((member) => member.lock === lock).map((member) => [member.root, member.define(members, hits)] as const)),
                        sources,
                        executables: ['uv'],
                        environment: ['PIXI_WORKSPACE_MANIFEST', 'PIXI_PROJECT_MANIFEST'],
                        warnings,
                    })),
                    Effect.fromResult,
                ),
            );
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
