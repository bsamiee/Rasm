import { basename, join, matchesGlob, posix, resolve } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { createPlugin } from '@rasm/nx/plugin';
import { run } from '@rasm/process/run';
import { inc, major, minor, minSatisfying, RANGE_PATTERN } from '@renovatebot/pep440';
import { Array, Cause, Config, Effect, FileSystem, Function, Glob, Graph, identity, Option, Order, Predicate, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';
import { Ini, Toml } from 'effect/encoding';
import which from 'which';

// --- [TYPES] ---------------------------------------------------------------------------

interface PixiWorkspace {
    readonly lock: string;
    readonly manifest: string;
}

interface WorkspaceMember {
    readonly name: string;
    readonly root: string;
    readonly named: boolean;
    readonly owner: boolean;
    readonly base: string;
    readonly distribution: string;
    readonly packaged: boolean;
    readonly versioned: boolean;
    readonly publishable: boolean;
    readonly needsPixi: boolean;
    readonly project: ProjectManifest | undefined;
    readonly blender: boolean;
    readonly tests: readonly string[];
    readonly dependencies: readonly string[];
    readonly locals: readonly string[];
    readonly configuration: (tool: string) => string | undefined;
    readonly environment: (tool: string, groupName?: string) => Result.Result<{ readonly group: string | undefined; readonly selection: readonly string[]; readonly projects: readonly string[] }, void>;
}

interface LoadedWorkspace {
    readonly lock: string;
    readonly root: string;
    readonly sources: readonly string[];
    readonly index: string | undefined;
    readonly leaves: readonly string[];
    readonly manifests: readonly string[];
    readonly warnings: readonly string[];
    readonly projects: readonly WorkspaceMember[];
}

interface CheckerSpec {
    readonly kind: 'member' | 'owner' | 'test' | 'bench';
    readonly command: Array.NonEmptyReadonlyArray<string>;
    readonly cwd?: string;
    readonly paths?: readonly string[];
    readonly inputPaths?: readonly string[];
    readonly memberProjects?: readonly string[];
    readonly nestedExclusions?: readonly string[];
    readonly list?: (paths: readonly string[]) => readonly string[];
    readonly matches?: readonly string[];
    readonly ignore?: string;
    readonly sources?: readonly string[];
    readonly configs?: readonly string[];
    readonly variables?: readonly string[];
    readonly environment?: Record.ReadonlyRecord<string, string>;
    readonly resolves?: boolean;
    readonly locked?: boolean;
    readonly scoped?: boolean;
    readonly resolve?: WorkspaceMember['environment'] extends (...args: never[]) => infer R ? () => R : never;
    readonly cacheable?: boolean;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'pyproject.toml';
const BLENDER_MANIFEST = 'blender_manifest.toml';
const PYTEST = { 'pytest.toml': [], '.pytest.toml': [], 'pytest.ini': [], '.pytest.ini': [], [MANIFEST]: ['tool', 'pytest'], 'tox.ini': ['pytest'], 'setup.cfg': ['tool:pytest'] } as const;
const CLAUSES = new RegExp(RANGE_PATTERN, 'giu');
const PYTHON = ['*.py', '*.pyi'];
const BENCHMARKS = 'bench_*.py';
const UV_VERSION = { runtime: 'uv --color never --project . self version --short' } as const;
const ENVIRONMENT_VARS = ['PATH', 'PIXI_WORKSPACE_MANIFEST', 'PIXI_PROJECT_MANIFEST'] as const;
const TYPE_CHECKERS = new Set(['mypy', 'ty', 'refurb']);
const STUBS_CLASSIFIER = 'Typing :: Stubs Only';

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct(
        Struct.Record(
            ['outputPath', 'environmentPath', 'benchmarkPath', 'buildTargetName', 'checkTargetName', 'checkPythonTargetName', 'testTargetName', 'benchTargetName', 'installTargetName', 'upgradeTargetName', 'upgradeUvTargetName', 'upgradePixiTargetName', 'attachTargetName', 'cleanTargetName'],
            Schema.optionalKey(Schema.NonEmptyString),
        ),
    ),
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
const Patterns = Schema.Struct({ python_files: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.String)])) });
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

const selfAndAncestors = (at: string, context: createPlugin<Options>): readonly string[] => [at, ...context.ancestors(at)];

const outermostRoots = (roots: readonly string[], context: createPlugin<Options>): readonly string[] => {
    const distinct = new Set(roots);
    return [...distinct].filter((at) => context.ancestors(at).every((ancestor) => !distinct.has(ancestor)));
};

const relativeProject = (from: string, to: string): string => posix.relative(from, to) || '.';
const option = (name: string, value: string | undefined): readonly string[] => (value === undefined ? [] : [name, value]);
const input = (folder: string, ...globs: readonly string[]) => posix.join('{workspaceRoot}', escapeGlob(folder), ...globs);
const glob = (context: createPlugin<Options>, globs: readonly string[], label: string) => Effect.tryPromise({ try: () => context.multiGlob(globs), catch: (cause) => new Cause.UnknownError(cause, label) });

const detectPixi = Effect.fnUntraced(function* (context: createPlugin<Options>) {
    const stated = yield* Config.option(Config.String('PIXI_WORKSPACE_MANIFEST').pipe(Config.orElse(() => Config.String('PIXI_PROJECT_MANIFEST')))).pipe(Effect.map(Option.filter(String.isNonEmpty)));
    return yield* Option.match(stated, {
        onSome: Effect.fnUntraced(function* (rawManifest) {
            const manifest = context.relativize(resolve(context.workspaceRoot, rawManifest));
            const lock = posix.join(posix.dirname(manifest), 'pixi.lock');
            const [found = []] = yield* glob(context, [escapeGlob(lock)], `Failed to probe Pixi lockfile ${lock}`);
            return { workspace: found.includes(lock) ? { lock, manifest } : undefined, watch: [escapeGlob(lock), escapeGlob(manifest)] };
        }),
        onNone: () =>
            glob(context, ['{pixi.lock,.config/pixi.lock}', '{pixi.toml,.config/pixi.toml,pyproject.toml}'], 'Failed to probe Pixi lockfiles').pipe(
                Effect.map(([locks = [], manifests = []]) =>
                    Option.fromUndefinedOr(locks.find((at) => at === '.config/pixi.lock') ?? locks[0]).pipe(
                        Option.match({
                            onNone: () => ({ workspace: undefined, watch: ['{pixi.lock,.config/pixi.lock}'] }),
                            onSome: (lock) => {
                                const folder = posix.dirname(lock);
                                const manifest = manifests.find((at) => at === posix.join(folder, 'pixi.toml')) ?? manifests.find((at) => at === posix.join(folder, 'pyproject.toml')) ?? posix.join(folder, 'pixi.toml');
                                return { workspace: { lock, manifest }, watch: [escapeGlob(lock), escapeGlob(manifest)] };
                            },
                        }),
                    ),
                ),
            ),
    });
});

const buildDependencyGraph = (resolution: Metadata['resolution'], follow: Predicate.Predicate<string> = Function.constTrue) => {
    const indices = new Map<string, Graph.NodeIndex>();
    const graph = Graph.directed<string, void>((mutable) => {
        Record.keys(resolution).forEach((id) => {
            indices.set(id, Graph.addNode(mutable, id));
        });
        Array.fromIterable(indices)
            .filter(([id]) => follow(id))
            .forEach(([id, from]) => {
                (resolution[id]?.dependencies ?? [])
                    .flatMap(({ id: target }) => Array.fromNullishOr(indices.get(target)))
                    .forEach((to) => {
                        Graph.addEdge(mutable, from, to, undefined);
                    });
            });
    });
    return (starts: readonly string[]): ReadonlySet<string> => {
        const roots = starts.flatMap((id) => Array.fromNullishOr(indices.get(id)));
        return roots.length === 0 ? new Set(starts) : new Set(graph.pipe(Graph.dfs({ start: roots }), Graph.values));
    };
};

const readWorkspace = Effect.fnUntraced(function* (lock: string, pixi: { readonly workspace: PixiWorkspace | undefined; readonly watch: readonly string[] }, context: createPlugin<Options>) {
    const fs = yield* FileSystem.FileSystem;
    const uv = ['uv', '--color', 'never', 'workspace'] as const;
    const cwd = join(context.workspaceRoot, posix.dirname(lock));
    const reply = yield* Effect.result(
        run([...uv, 'metadata', '--project', '.', '--frozen', '--preview-features', 'workspace-metadata', '--output-version', 'preview', '--quiet'], {
            cwd,
            env: { UV_PROJECT_ENVIRONMENT: posix.join(posix.basename(lock), 'environment') },
        }),
    );
    const metadata = yield* Result.match(reply, {
        onSuccess: ({ stdout }) => Schema.decodeEffect(MetadataJson)(stdout),
        onFailure: (refusal) =>
            Effect.mapBoth(Effect.all([run([...uv, 'list', '--project', '.'], { cwd }), run([...uv, 'list', '--project', '.', '--paths'], { cwd })], { concurrency: 'unbounded' }), {
                onFailure: () => refusal,
                onSuccess: ([{ stdout: names }, { stdout: paths }]): Metadata => ({
                    workspace: { path: cwd, id: cwd },
                    members: Iterator.zipKeyed({ name: String.linesIterator(names), path: String.linesIterator(paths) })
                        .map(({ name, path }) => ({ name, path, id: name }))
                        .toArray(),
                    resolution: {},
                }),
            }),
    });
    const { resolution } = metadata;
    const root = context.relativize(metadata.workspace.path);
    const members = metadata.members.map(({ name, id, path }) => ({ name, id, root: context.relativize(path), named: true }));
    const hasOwnMember = members.some((member) => member.root === root);
    const locals = Record.filterMap(resolution, ({ source }) => Result.map(Result.fromNullishOr(source?.editable ?? source?.virtual ?? source?.directory ?? source?.path, Function.constVoid), context.relativize));
    const baseRoots = hasOwnMember ? members.map(Struct.get('root')) : [...members.map(Struct.get('root')), root];
    const folders = Array.dedupe([...baseRoots, ...Record.values(locals)].flatMap((at) => selfAndAncestors(at, context)));
    const manifestGlobs = baseRoots.flatMap((at) => [escapeGlob(posix.join(at, 'project.json')), escapeGlob(posix.join(at, 'package.json')), escapeGlob(posix.join(at, BLENDER_MANIFEST)), escapeGlob(posix.join(at, '__init__.py'))]);
    const sources = [escapeGlob(lock), '**/uv.lock', ...pixi.watch, ...Array.cartesianWith(folders, Record.keys(PYTEST), posix.join).map(escapeGlob), ...manifestGlobs];
    const files = Array.dedupe((yield* glob(context, sources, `Failed to glob workspace manifests for ${lock}`)).flat());
    const hasRootManifest = files.includes(posix.join(root, 'project.json')) || files.includes(posix.join(root, 'package.json'));
    const projects = hasOwnMember ? members : [...members, { name: basename(metadata.workspace.path), id: metadata.workspace.id, root, named: !hasRootManifest }];
    const tables = new Map(
        yield* Effect.validate(
            files.filter((at) => posix.basename(at) in PYTEST),
            (at) => Effect.flatMap(fs.readFileString(join(context.workspaceRoot, at)), (text) => (posix.extname(at) === '.toml' ? Effect.fromResult(Toml.parse(text)) : Effect.succeed(Ini.parse(text)))).pipe(Effect.mapBoth({ onFailure: ({ message }) => `${at}: ${message}`, onSuccess: (table) => [at, table] as const })),
            { concurrency: 'unbounded' },
        ).pipe(Effect.mapError((errors) => new Cause.UnknownError(errors, `${lock}: ${errors.join('; ')}`))),
    );
    const read = (file: string, keys: readonly string[]) => keys.reduce<unknown>((table, key) => (Predicate.hasProperty(table, key) ? table[key] : undefined), tables.get(file));
    const project = (id: string) => Option.flatMap(Record.get(locals, id), (at) => Schema.decodeUnknownOption(ProjectManifest)(read(posix.join(at, MANIFEST), ['project']))).pipe(Option.getOrUndefined);
    const dependencies = (id: string) => (resolution[id]?.dependencies ?? []).map(Struct.get('id'));
    const extras = (id: string) => [id, ...(resolution[id]?.optional_dependencies ?? []).map(Struct.get('id'))];
    const names = (ids: Iterable<string>) =>
        Array.dedupe(
            Array.fromIterable(ids).flatMap((id) => {
                const folder = locals[id];
                const declared = resolution[id]?.name;
                return folder === undefined || declared === undefined ? [] : [context.readProjectName(folder, declared)];
            }),
        ).toSorted();
    const reach = buildDependencyGraph(resolution);
    const ownedNodes = new Set([...Record.keys(locals), ...Record.values(resolution).flatMap(({ dependency_groups = [], optional_dependencies = [] }) => [...dependency_groups, ...optional_dependencies].map(Struct.get('id')))]);
    const reachDeclared = buildDependencyGraph(resolution, (id) => ownedNodes.has(id));
    const isSdistOnly = (id: string) => Predicate.isNotNullish(resolution[id]?.sdist) && (resolution[id].wheels?.length ?? 0) === 0;
    const shared = projects.flatMap((member) => (member.root === root ? (resolution[member.id]?.dependency_groups ?? []) : []));
    const memberRoots = members.map(Struct.get('root'));
    return {
        lock,
        root,
        sources,
        index: Option.getOrElse(Schema.decodeUnknownOption(Indexes)(read(posix.join(root, MANIFEST), ['tool', 'uv', 'index'])), Array.empty<Indexes[number]>).find((row) => row['publish-url'] !== undefined)?.name,
        leaves: memberRoots.filter((at) => !projects.some((other) => other.root !== at && selfAndAncestors(other.root, context).includes(at))),
        manifests: [...tables.keys()].filter((at) => posix.basename(at) === MANIFEST),
        warnings: Result.isFailure(reply) ? [`no checker, test, or build target from ${lock}, uv lock rewrites it: ${reply.failure.message}`] : [],
        projects: projects.map((member): WorkspaceMember => {
            const { dependency_groups: own = [], source, version = '*' } = { ...resolution[member.id] };
            const owner = member.root === root;
            const groups = [...own, ...shared];
            const memberAncestors = selfAndAncestors(member.root, context);
            const entryIds = [member.id, ...(owner ? members.map(Struct.get('id')) : [])].flatMap(extras);
            const closure = reach(entryIds);
            const declaredClosure = reachDeclared(entryIds);
            const settings = Option.getOrUndefined(Array.findFirst(Array.cartesian(memberAncestors, Record.toEntries(PYTEST)), ([folder, [file, keys]]) => Schema.decodeUnknownOption(Settings)(read(posix.join(folder, file), keys))));
            const patterns = settings?.python_files ?? settings?.ini_options?.python_files ?? settings?.pytest?.python_files ?? ['test_*.py', '*_test.py'];
            const manifestProject = project(member.id);
            const { classifiers = [], dynamic = [], version: manifestVersion } = manifestProject ?? {};
            const packaged = source?.editable !== undefined;
            const versioned = packaged && manifestVersion !== undefined && !dynamic.includes('version');
            return {
                name: member.name,
                root: member.root,
                named: member.named,
                owner,
                base: files.includes(posix.join(member.root, '__init__.py')) ? posix.dirname(member.root) : member.root,
                distribution: `${member.name.replaceAll('-', '_')}-${version}`,
                packaged,
                versioned,
                publishable: versioned && !dynamic.includes('classifiers') && !classifiers.some((classifier) => classifier.startsWith('Private ::')),
                needsPixi: pixi.workspace !== undefined && Array.fromIterable(closure).some(isSdistOnly),
                project: manifestProject,
                blender: files.includes(posix.join(member.root, BLENDER_MANIFEST)),
                tests: Predicate.isString(patterns) ? patterns.split(/\s+/u).filter(String.isNonEmpty) : patterns,
                dependencies: Array.dedupe(
                    extras(member.id)
                        .flatMap(dependencies)
                        .flatMap((id) => Array.fromNullishOr(locals[id])),
                ).filter((at) => at !== member.root),
                locals: names(reach([member.id])),
                configuration: (tool: string) => memberAncestors.map((folder) => posix.join(folder, MANIFEST)).find((file) => read(file, ['tool', tool]) !== undefined),
                environment: (tool: string, groupName?: string) => {
                    const providers = new Set(Record.keys(Record.filter(resolution, ({ name }, id) => name === tool && !(id in locals))));
                    const included = !declaredClosure.isDisjointFrom(providers);
                    const eligible = groups.filter(({ name }) => (groupName === undefined ? name !== 'bench' : name === groupName));
                    const direct = eligible.values().filter(({ id }) => !providers.isDisjointFrom(new Set(dependencies(id))));
                    const indirect = (included && groupName === undefined ? [] : eligible).values().filter(({ id }) => !reachDeclared([id]).isDisjointFrom(providers));
                    const { value: group } = Iterator.concat(direct, indirect).next();
                    const shadowed = own.some(({ name, id }) => name === group?.name && id !== group.id);
                    const loaded = Array.some<string>((kind) => !kind.endsWith('.plugins') || kind === `${tool}.plugins`);
                    const plugins = (group === undefined ? [] : dependencies(group.id)).filter((id) => {
                        const manifest = project(id);
                        const excludedStubs = !TYPE_CHECKERS.has(tool) && (manifest?.classifiers ?? []).includes(STUBS_CLASSIFIER);
                        return !excludedStubs && Array.match(Record.keys(manifest?.['entry-points'] ?? {}), { onEmpty: Function.constTrue, onNonEmpty: loaded });
                    });
                    const memberNxName = context.readProjectName(member.root, member.name);
                    return Result.fromNullishOr((groupName === undefined && included) || group !== undefined ? { group: group?.name, selection: owner || shadowed ? ['--all-packages'] : ['--package', member.name], projects: names(plugins).filter((name) => name !== memberNxName) } : undefined, Function.constVoid);
                },
            };
        }),
    };
});

const lowestPythonMinor = (range: string): readonly string[] => {
    const bounds = [...range.matchAll(CLAUSES)].flatMap(({ groups }) => Array.fromNullishOr(groups?.['version']));
    const nearest = bounds.flatMap((bound) => [bound, ...Array.fromNullishOr(inc(bound, 'patch')), ...Array.fromNullishOr(inc(bound, 'minor'))]);
    return Array.fromNullishOr(minSatisfying(nearest, range)).flatMap((lowest) => ['--python-version', `${major(lowest)}.${minor(lowest)}`]);
};

const buildMemberPlan = (workspace: LoadedWorkspace, member: WorkspaceMember, options: Options, pixi: PixiWorkspace | undefined, context: createPlugin<Options>) => {
    const { name, root, base, owner, needsPixi, project: { 'requires-python': range = '' } = {} } = member;
    const namedInput = context.input(root);
    const resolvePath = (template: string | undefined) => UndefinedOr.map(template, (at) => context.resolveOutput(at, root, name));
    const [outputPath, environmentPath, benchmarkPath] = [resolvePath(options.outputPath), resolvePath(options.environmentPath), resolvePath(options.benchmarkPath)];
    const folder = outputPath ?? posix.join(workspace.root, 'dist');
    const exclusions = [folder, ...Array.fromNullishOr(environmentPath)].filter((at) => selfAndAncestors(at, context).includes(root)).map((at) => `!${input(at, '**', '*')}`);
    const files = [posix.join('{projectRoot}', '**', '*'), ...exclusions];
    const settings = ['.python-version', '.python-versions', 'uv.toml'].map((file) => input(workspace.root, file));
    const pixiInputs = needsPixi && pixi !== undefined ? [input(pixi.lock)] : [];
    const resolution = [...settings, input(workspace.lock), ...pixiInputs];
    const locking = [...workspace.manifests.map((file) => input(file)), ...resolution];
    const python = lowestPythonMinor(range);
    const cache = (tool: string) => UndefinedOr.map(environmentPath, (at) => posix.relative(base, posix.join(at, `.${tool}_cache`)));
    const configuration = (tool: string) => UndefinedOr.map(member.configuration(tool), (file) => posix.relative(base, file));
    const leaves = workspace.leaves.filter((leaf) => leaf === root);
    const pytestBase = {
        cwd: workspace.root,
        paths: member.blender ? [] : leaves,
        list: (paths: readonly string[]) => [...paths, ...(environmentPath === undefined ? [] : ['-o', `cache_dir=${posix.join('$NX_WORKSPACE_ROOT', environmentPath, '.pytest_cache')}`])],
        sources: ['*'],
        configs: [...Record.keys(PYTEST), 'conftest.py'],
        variables: ['PYTEST_ADDOPTS', 'PYTEST_PLUGINS', 'PYTEST_DISABLE_PLUGIN_AUTOLOAD'],
        locked: true,
    };
    const otherMembers = owner ? workspace.projects.filter((other) => other.root !== root) : [];
    const otherMemberRoots = new Set(otherMembers.map(Struct.get('root')));
    const otherMemberNames = Array.dedupe(otherMembers.map((other) => context.readProjectName(other.root, other.name))).toSorted();
    const nestedOwnMembers = outermostRoots(
        otherMembers.map(Struct.get('root')).filter((at) => context.isContained(posix.relative(root, at))),
        context,
    );
    const specs: readonly CheckerSpec[] = [
        {
            kind: 'owner',
            command: ['ty', 'check', '--error-on-warning', '--exclude-scripts'],
            cwd: workspace.root,
            paths: owner
                ? [
                      workspace.root,
                      ...outermostRoots(
                          workspace.projects.map(Struct.get('root')).filter((at) => !context.isContained(posix.relative(workspace.root, at))),
                          context,
                      ),
                  ]
                : [],
            inputPaths: owner ? [workspace.root] : [],
            memberProjects: otherMemberNames,
            nestedExclusions: nestedOwnMembers,
            configs: ['ty.toml', MANIFEST],
            sources: [...PYTHON, MANIFEST, '.ignore', '.gitignore'],
            variables: ['TY_UV', 'TY_CONFIG_FILE'],
            environment: { UV_LOCKED: 'true' },
            locked: true,
            scoped: true,
        },
        { kind: 'member', command: ['mypy'], list: (paths) => [...paths, ...python, ...option('--cache-dir', cache('mypy'))] },
        { kind: 'member', command: ['refurb'], list: (paths) => [...option('--config-file', configuration('refurb')), ...python, ...paths, ...(environmentPath === undefined ? [] : ['--']), ...option('--cache-dir', cache('refurb'))] },
        { kind: 'member', command: ['vulture'], list: (paths) => [...option('--config', configuration('vulture')), ...paths], matches: ['*.py'], configs: [MANIFEST], variables: [], resolves: false },
        {
            ...pytestBase,
            kind: 'test',
            command: ['pytest'],
            list: (paths) => [
                ...pytestBase.list(paths),
                ...paths.flatMap((at) => {
                    const directory = at.replaceAll(/[[?*]/gu, '[$&]');
                    return [`--ignore-glob=${posix.join(directory, BENCHMARKS)}`, `--ignore-glob=${posix.join(directory, '*', BENCHMARKS)}`];
                }),
            ],
            matches: member.tests,
            ignore: BENCHMARKS,
            resolve: () => Result.orElse(member.environment('pytest', 'test'), () => member.environment('pytest')),
        },
        {
            ...pytestBase,
            kind: 'bench',
            command: ['pytest', '-p', 'benchmark', '-o', `python_files=${BENCHMARKS}`, ...(benchmarkPath === undefined ? [] : ['--benchmark-autosave', '--benchmark-storage', posix.relative(workspace.root, benchmarkPath)])],
            matches: [BENCHMARKS],
            resolve: () => member.environment('pytest-benchmark', 'bench'),
            cacheable: false,
        },
    ];
    const checks = Array.filterMap(
        specs,
        ({
            kind,
            command,
            cwd = base,
            paths = leaves,
            inputPaths = paths,
            memberProjects = [],
            nestedExclusions = [],
            list = identity<readonly string[]>,
            matches = PYTHON,
            ignore,
            sources = matches,
            configs = ['mypy.ini', '.mypy.ini', MANIFEST, 'setup.cfg'],
            variables = ['MYPYPATH'],
            environment: extraEnv = {},
            resolves = true,
            locked = false,
            scoped = false,
            resolve: resolveTool = () => member.environment(Array.headNonEmpty(command)),
            cacheable = true,
        }) =>
            Result.map(paths.length > 0 ? resolveTool() : Result.failVoid, ({ group, selection, projects }) => {
                const environment = UndefinedOr.map(environmentPath, (at) => posix.join(at, group ?? '.venv'));
                const prefix: Array.NonEmptyReadonlyArray<string> = ['uv', 'run', locked ? '--locked' : '--frozen', '--no-active', environment === undefined ? '--isolated' : '--exact', '--project', relativeProject(cwd, workspace.root), ...selection, '--all-extras', '--no-default-groups', ...option('--group', group)];
                const env = { ...extraEnv, ...(environment !== undefined && { UV_PROJECT_ENVIRONMENT: posix.relative(workspace.root, environment) }) };
                const configFolders = Array.dedupe([cwd, ...paths].flatMap((at) => selfAndAncestors(at, context))).filter((at) => !otherMemberRoots.has(at));
                const projectInputs: NonNullable<TargetConfiguration['inputs']> = [
                    ...(memberProjects.length > 0 ? [{ input: 'default', projects: [...memberProjects] }] : []),
                    ...(resolves
                        ? [
                              `^${namedInput}`,
                              ...(projects.length > 0
                                  ? [
                                        { input: namedInput, projects: [...projects] },
                                        { input: namedInput, projects: [...projects], dependencies: true },
                                    ]
                                  : []),
                          ]
                        : []),
                ];
                const inputs: NonNullable<TargetConfiguration['inputs']> = [
                    ...Array.cartesianWith(inputPaths, sources, (at, pattern) => input(at, '**', pattern)),
                    ...exclusions,
                    ...nestedExclusions.map((at) => `!${input(at, '**', '*')}`),
                    ...Array.cartesianWith(configFolders, configs, (at, file) => input(at, file)),
                    ...variables.map((variable) => ({ env: variable })),
                    { runtime: `uv --color never python find --show-version --project ${quoteShellArg(workspace.root)}` },
                    UV_VERSION,
                    ...(locked ? locking : resolution),
                    ...projectInputs,
                ];
                return {
                    kind,
                    entry: { command: Array.appendAll(prefix, [...command, ...list(paths.map((at) => relativeProject(cwd, at)))]), cwd, ...(Struct.keys(env).length > 0 && { env }) },
                    inputs,
                    cacheable,
                    scoped,
                    ignore,
                    patterns: Array.cartesianWith(paths, matches, (at, file) => posix.join(escapeGlob(at), '**', file)),
                    helpCommand: `uv run ${command.join(' ')} --help`,
                };
            }),
    );
    const cachePatterns = [...leaves.map((leaf) => posix.join(Glob.escape(leaf), '**', '__pycache__')), ...(owner ? [Glob.escape(posix.join(root, '.venv'))] : [])];
    const { named, dependencies, packaged, versioned, publishable, distribution, project: { scripts = {} } = {} } = member;
    return {
        patterns: checks.flatMap(Struct.get('patterns')),
        build: (foreignRoots: readonly string[], matched: ReadonlyMap<string, readonly string[]>, shallowest: string, allMemberRoots: ReadonlySet<string>) => {
            const excluded = outermostRoots(
                foreignRoots.filter((at) => at !== root && context.isContained(posix.relative(root, at))),
                context,
            );
            const belongs = (file: string) => excluded.every((at) => !context.isContained(posix.relative(at, file)));
            const applicable = checks.filter(({ ignore, patterns, scoped }) => patterns.some((pattern) => (matched.get(pattern) ?? []).some((file) => (ignore === undefined || !matchesGlob(posix.basename(file), ignore)) && (!scoped || belongs(file)))));
            const rootPixi = root === '.' ? pixi : undefined;
            const publishProject = quoteShellArg(workspace.root);
            const publishIndex = option('--index', UndefinedOr.map(workspace.index, quoteShellArg));
            const excludedInputs = excluded.map((at) => `!${input(at, '**', '*')}`);
            const checkerSteps = applicable.filter(({ kind }) => kind === 'member' || kind === 'owner');
            const excludedArguments = excluded.flatMap((at) => ['--exclude', `./${Glob.escape(posix.relative(root, at)).replaceAll(' ', globalThis.String.raw`\ `)}/`]);
            const checkSteps = [
                ...(owner ? [{ entry: { command: ['uv', 'lock', '--check', '--project', '.'] as const, cwd: root }, inputs: [...locking, UV_VERSION, { env: 'UV_PREVIEW_FEATURES' }] satisfies NonNullable<TargetConfiguration['inputs']> }] : []),
                ...checkerSteps.map(({ entry, inputs, scoped }) => ({ entry: scoped ? { ...entry, command: Array.appendAll(entry.command, excludedArguments) } : entry, inputs: [...inputs, ...excludedInputs] })),
            ];
            const [firstChecker] = checkerSteps;
            const checkTarget: TargetConfiguration = {
                executor: context.nxExecutor('run'),
                cache: true,
                options: { commands: checkSteps.map(Struct.get('entry')), parallel: true },
                inputs: Array.dedupe(checkSteps.flatMap(Struct.get('inputs'))),
                metadata: { help: firstChecker === undefined ? { command: 'uv lock --help', example: { args: ['--offline'] } } : { command: firstChecker.helpCommand, example: {} } },
            };
            const targets = [
                ...(checkSteps.length === 0 ? [] : [root === '.' ? { verb: 'check', tool: 'python', target: checkTarget } : { verb: 'check', merge: true, target: checkTarget }]),
                ...(owner
                    ? [
                          {
                              verb: 'upgrade',
                              tool: 'uv',
                              target: {
                                  executor: context.nxExecutor('upgrade'),
                                  options: { cwd: root, commands: [{ apply: ['uv', 'lock', '--upgrade', '--project', '.'], preview: ['uv', 'lock', '--upgrade', '--project', '.', '--dry-run'] }] },
                                  inputs: locking,
                                  metadata: { help: { command: 'uv lock --help', example: { options: { dryRun: true } } } },
                              } satisfies TargetConfiguration,
                          },
                      ]
                    : []),
                ...(rootPixi === undefined
                    ? []
                    : [
                          {
                              verb: 'upgrade',
                              tool: 'pixi',
                              technology: 'pixi',
                              target: {
                                  executor: context.nxExecutor('upgrade'),
                                  options: { cwd: '.', commands: [{ apply: ['pixi', 'update', '--manifest-path', rootPixi.manifest], preview: ['pixi', 'update', '--manifest-path', rootPixi.manifest, '--dry-run'] }] },
                                  inputs: [input(rootPixi.manifest), input(rootPixi.lock)],
                                  metadata: { description: 'Moves Pixi packages to the newest release their requirement allows', help: { command: 'pixi update --help', example: { options: { dryRun: true } } } },
                              } satisfies TargetConfiguration,
                          },
                      ]),
                ...(packaged
                    ? [
                          {
                              verb: 'build',
                              ...(versioned && { release: true }),
                              target: {
                                  executor: 'nx:run-commands',
                                  cache: true,
                                  options: {
                                      command: ['uv', 'build', '--project', '.', '--package', name, '--no-sources', ...(outputPath === undefined ? [] : ['--out-dir', posix.relative(workspace.root, outputPath), '--clear', '--no-create-gitignore'])],
                                      cwd: workspace.root,
                                  },
                                  inputs: [...files, input(workspace.root, MANIFEST), ...settings, ...pixiInputs, UV_VERSION],
                                  outputs: outputPath === undefined ? [`${distribution}.tar.gz`, `${distribution}-*.whl`, '.gitignore'].map((file) => input(folder, file)) : [posix.join('{workspaceRoot}', outputPath)],
                                  metadata: { help: { command: 'uv build --help', example: { args: ['--wheel'] } } },
                              } satisfies TargetConfiguration,
                          },
                      ]
                    : []),
                ...applicable
                    .filter((check) => check.kind === 'test' || check.kind === 'bench')
                    .map((check) => ({
                        verb: check.kind,
                        target: {
                            executor: 'nx:run-commands',
                            cache: check.cacheable,
                            options: { command: check.entry.command, cwd: check.entry.cwd, ...(check.entry.env !== undefined && { env: check.entry.env }) },
                            inputs: Array.dedupe([...check.inputs, ...excludedInputs]),
                            metadata: { help: { command: check.helpCommand, example: {} } },
                        } satisfies TargetConfiguration,
                    })),
                ...(packaged && !Record.isEmptyRecord(scripts)
                    ? [
                          {
                              verb: 'install',
                              target: {
                                  command: [
                                      'uv --color never export --project',
                                      quoteShellArg(relativeProject(root, workspace.root)),
                                      '--locked --package',
                                      quoteShellArg(name),
                                      '--no-default-groups --no-emit-local --no-hashes --quiet | uv --project . tool install --constraints -',
                                      ...member.locals.map((local) => `--reinstall-package ${quoteShellArg(local)}`),
                                      ...option('--python', range === '' ? undefined : quoteShellArg(range)),
                                      '.',
                                  ].join(' '),
                                  options: { cwd: root },
                                  inputs: [...files, ...resolution],
                                  metadata: { description: 'Installs the member scripts at the versions uv.lock pins', help: { command: 'uv tool install --help', example: { args: ['--editable'] } } },
                              } satisfies TargetConfiguration,
                          },
                      ]
                    : []),
                ...(publishable
                    ? [
                          {
                              name: 'nx-release-publish',
                              target: {
                                  executor: context.nxExecutor('release-publish'),
                                  dependsOn: [context.targetName('build')],
                                  inputs: [{ dependentTasksOutputFiles: '**/*.whl' }, { dependentTasksOutputFiles: '**/*.tar.gz' }],
                                  options: {
                                      commands: [['uv', '--project', publishProject, 'publish', ...publishIndex, '{args.file}'].join(' ')],
                                      preview: [['uv', '--project', publishProject, 'publish', '--dry-run', ...publishIndex, '{args.file}'].join(' ')],
                                      credentials: ['ACTIONS_ID_TOKEN_REQUEST_URL'],
                                  },
                                  metadata: { help: { command: 'uv publish --help', example: { options: { dryRun: true } } } },
                              } satisfies TargetConfiguration,
                          },
                      ]
                    : []),
            ];
            const commands = root === posix.dirname(shallowest) ? ([['uv', '--project', '.', 'cache', 'prune']] as const) : [];
            const cacheCommands = rootPixi === undefined ? [] : ([['pixi', 'clean', '--manifest-path', rootPixi.manifest]] as const);
            const mergedCachePatterns = [...cachePatterns, ...(applicable.length > 0 && environmentPath !== undefined ? [Glob.escape(environmentPath)] : [])];
            const hasClean = commands.length > 0 || cacheCommands.length > 0 || mergedCachePatterns.length > 0;
            const linkedDependencies = dependencies.filter((at) => allMemberRoots.has(at)).map((at) => `directory:${escapeGlob(at)}`);
            return [
                root,
                {
                    ...(named && { name }),
                    ...(rootPixi !== undefined && { metadata: { technologies: ['python', 'pixi'] } }),
                    ...(versioned && { release: { version: { versionActionsOptions: { lock: workspace.lock } } } }),
                    ...(linkedDependencies.length > 0 && { implicitDependencies: linkedDependencies }),
                    ...(hasClean && { clean: { ...(commands.length > 0 && { commands, cwd: root }), ...(cacheCommands.length > 0 && { cacheCommands }), ...(mergedCachePatterns.length > 0 && { cachePatterns: mergedCachePatterns }) } }),
                    targets,
                },
            ] as const;
        },
    };
};

const prepareWorkspaces = Effect.fnUntraced(function* (missed: Array.NonEmptyReadonlyArray<string>, options: Options, context: createPlugin<Options>) {
    const missedSet = new Set<string>(missed);
    const [uvBinary, pixi] = yield* Effect.all([Effect.tryPromise({ try: () => which('uv', { nothrow: true }), catch: (cause) => new Cause.UnknownError(cause, 'Failed to locate uv binary on PATH') }).pipe(Effect.map(Array.fromNullishOr)), detectPixi(context)], { concurrency: 'unbounded' });
    const loaded = yield* Effect.forEach(context.configFiles, (lock) => Effect.result(readWorkspace(lock, pixi, context)).pipe(Effect.map((result) => [lock, result] as const)), { concurrency: 'unbounded' });
    const allSucceeded = Array.getSuccesses(loaded.map(([, result]) => result));
    const plansByLock = new Map(allSucceeded.filter((workspace) => missedSet.has(workspace.lock)).map((workspace) => [workspace.lock, workspace.projects.map((member) => buildMemberPlan(workspace, member, options, pixi.workspace, context))]));
    const globs = Array.dedupe([...plansByLock.values()].flat().flatMap(Struct.get('patterns')));
    const globbed = globs.length === 0 ? [] : yield* glob(context, globs, 'Failed to glob Python checker targets');
    const matched = new Map(Iterator.zip([globs, globbed]));
    const allProjects = allSucceeded.flatMap((workspace) => workspace.projects.map(({ root, name }) => ({ lock: workspace.lock, root, name })));
    const allMemberRoots = new Set(allProjects.map(Struct.get('root')));
    const generatedPaths = allProjects.flatMap(({ root, name }) => [options.environmentPath, options.outputPath].flatMap(Array.fromNullishOr).map((template) => context.resolveOutput(template, root, name)));
    const [shallowest = ''] = Array.sortWith(context.configFiles, (lock) => selfAndAncestors(posix.dirname(lock), context).length, Order.Number);
    const toNodeResult = (lock: string, workspace: LoadedWorkspace) => {
        const ownRoots = new Set(workspace.projects.map(Struct.get('root')));
        const foreignRoots = [...allProjects.filter(({ lock: ownerLock, root }) => ownerLock !== lock && !ownRoots.has(root)).map(Struct.get('root')), ...context.configFiles.map(posix.dirname).filter((at) => at !== workspace.root), ...generatedPaths];
        return {
            projects: Record.fromEntries((plansByLock.get(lock) ?? []).map(({ build }) => build(foreignRoots, matched, shallowest, allMemberRoots))),
            sources: workspace.sources,
            installed: uvBinary,
            environment: ENVIRONMENT_VARS,
            warnings: workspace.warnings,
        };
    };
    return new Map(loaded.map(([lock, result]) => [lock, Result.map(result, (workspace) => toNodeResult(lock, workspace))]));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: '**/uv.lock',
    options: Options,
    technology: 'python',
    versionActions: true,
    prepare: prepareWorkspaces,
    nodes: (lock, _options, _context, prepared) =>
        Option.match(Option.fromUndefinedOr(prepared.get(lock)), {
            onNone: () => undefined,
            onSome: Result.match({ onFailure: Effect.fail, onSuccess: identity }),
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
