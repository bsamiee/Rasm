import { globSync, lstatSync, readlinkSync, realpathSync, statSync } from 'node:fs';
import { devNull } from 'node:os';
import { dirname, join, posix, resolve } from 'node:path';
import process from 'node:process';
import { escapeGlob, hashArray, type TargetConfiguration } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Formatter, Function, Glob, Number, Option, Order, Predicate, Record, Schema, String, Struct, UndefinedOr } from 'effect';
import { UvEnvironment } from '#/uv-environment';
import { UvWorkspace } from '#/uv-workspace';

// --- [VALUES] --------------------------------------------------------------------------

const MANIFEST = 'pyproject.toml';
const SETTINGS = {
    mypy: { 'mypy.ini': ['mypy'], '.mypy.ini': ['mypy'], [MANIFEST]: ['tool', 'mypy'], 'setup.cfg': ['mypy'] },
    pytest: { 'pytest.toml': [], '.pytest.toml': [], 'pytest.ini': [], '.pytest.ini': [], [MANIFEST]: ['tool', 'pytest'], 'tox.ini': ['pytest'], 'setup.cfg': ['tool:pytest'] },
    refurb: { [MANIFEST]: ['tool', 'refurb'] },
    ty: { 'ty.toml': ['rules'], [MANIFEST]: ['tool', 'ty', 'rules'] },
    vulture: { [MANIFEST]: ['tool', 'vulture'] },
} as const satisfies Record<string, Record.ReadonlyRecord<string, readonly string[]>>;
const CONFIGS: ReadonlySet<string> = new Set(Record.values(SETTINGS).flatMap(Struct.keys));
const STUB_FILES = '*.pyi';
const PYTHON: readonly string[] = ['*.py', STUB_FILES];
const TYPED_SOURCES = [...PYTHON, 'py.typed'];
const IMPORTABLE = /^[\p{ID_Start}_]\p{ID_Continue}*(?:-stubs)?$/v;
const MAX_AUTO_WORKERS = 8;
const MEMBER_RULE = 'missing-direct-dependency';
const MYPY_WORKERS = 'MYPY_NUM_WORKERS';
const RESOLUTION = ['UV_CONFIG_FILE', 'UV_DEFAULT_INDEX', 'UV_EXCLUDE_NEWER', 'UV_INDEX', 'UV_NO_CONFIG', 'UV_PRERELEASE', 'UV_PREVIEW_FEATURES', 'UV_RESOLUTION'];
const PURE_BACKENDS = /^(?:flit_core|hatchling|uv_build)(?:\.|$)/v;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PYPROJECT]

const strings = Schema.Array(Schema.String);
const Patterns = Schema.Struct({ python_files: Schema.Union([Schema.String, strings]).pipe(Schema.optionalKey), timeout: Schema.optionalKey(Schema.Unknown) });
const PytestSettings = Patterns.mapFields(Struct.assign({ ini_options: Schema.optionalKey(Patterns), pytest: Schema.optionalKey(Patterns) }));
const MypyWorkers = Schema.Union([Schema.Literal('auto'), Schema.Int, Schema.FiniteFromString.check(Schema.isInt())]);
const MypySettings = Schema.Struct({ platform: Schema.optionalKey(Schema.String), disable_error_code: Schema.Union([strings, Schema.String]).pipe(Schema.optionalKey), num_workers: Schema.optionalKey(MypyWorkers) });
const TyRules = Schema.Struct({ all: Schema.optionalKey(Schema.String), [MEMBER_RULE]: Schema.optionalKey(Schema.String) });

const decodePytest = Schema.decodeUnknownOption(PytestSettings);
const decodeMypy = Schema.decodeUnknownOption(MypySettings);
const decodeMypyWorkers = Schema.decodeUnknownOption(MypyWorkers);
const decodeTyRules = Schema.decodeUnknownOption(TyRules);

// --- [OPTIONS]

const Options = Schema.Struct({
    ...Struct.Record(['outputPath', 'environmentPath', 'benchmarkPath'], Schema.optionalKey(Schema.NonEmptyString)),
    hostedManifests: NxWorkspace.listOf(Schema.NonEmptyString),
    typeCheckFiles: Schema.Record(Schema.NonEmptyString, Schema.Array(Schema.NonEmptyString)).pipe(Schema.optionalKey),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const flag = (name: string, value: string | undefined): readonly string[] => (value === undefined ? [] : [name, value]);
const exclude = (folder: string) => `!${NxWorkspace.fileset(folder, '**', '*')}`;
const outermostRoots = (roots: readonly string[]) => {
    const distinct = new Set(roots);
    return [...distinct].filter((root) => distinct.isDisjointFrom(new Set(NxWorkspace.ancestors(root))));
};
const resolveEditables = (workspaceRoot: string, dir: string) => {
    const folder = join(workspaceRoot, dir);
    const stat = lstatSync(folder, { throwIfNoEntry: false });
    const entries = stat?.isDirectory() === true ? globSync('**/*', { cwd: folder, exclude: ['**/__pycache__'], withFileTypes: true }).map((entry) => ({ stat: entry, path: join(entry.parentPath, entry.name) })) : [];
    const links = [...Array.fromNullishOr(stat).map((own) => ({ stat: own, path: folder })), ...entries].filter((entry) => entry.stat.isSymbolicLink()).map(Struct.get('path'));
    return {
        tracked: [folder, ...entries.filter((entry) => entry.stat.isDirectory()).map(Struct.get('path')), ...links],
        targets: links.flatMap((link) => {
            const target = UndefinedOr.liftThrowable((entry: string) => realpathSync(entry))(link) ?? resolve(dirname(link), readlinkSync(link));
            const rel = NxWorkspace.relativize(workspaceRoot, target);
            return NxWorkspace.isWorkspacePath(rel) ? [{ rel, link: NxWorkspace.relativize(workspaceRoot, link), isDir: statSync(target, { throwIfNoEntry: false })?.isDirectory() === true }] : [];
        }),
    };
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/uv.lock',
    options: Options,
    technology: 'python',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (_missed, context) {
        const configRoots = context.configFiles.map(posix.dirname);
        const [shallowest = '.'] = Array.sortWith(configRoots, (root) => NxWorkspace.ancestors(root).length, Order.Number);
        const workerOverride = context.env(MYPY_WORKERS).pipe(Option.flatMap(decodeMypyWorkers));
        const hostedFiles = new Set(context.options.hostedManifests);
        const editableCache = new Map<string, ReturnType<typeof resolveEditables>>();
        const editablesOf = (dir: string) => editableCache.getOrInsertComputed(dir, () => resolveEditables(context.workspaceRoot, dir));
        const settingFiles = `**/{${[...CONFIGS, ...context.options.hostedManifests.map(escapeGlob)].join(',')}}`;
        const [settingPaths = []] = yield* context.glob([settingFiles]);
        const files = new Set(settingPaths);
        const siblings = (yield* Effect.forEach(
            context.configFiles,
            (lock) => {
                const root = posix.dirname(lock);
                return UvWorkspace.read(context, root).pipe(
                    Effect.map(({ members }) => members),
                    Effect.orElseSucceed(() => []),
                    Effect.map((members) =>
                        Array.dedupeWith([...members, { name: context.readProjectName(root), root }], (a, b) => a.root === b.root).map((member) => ({
                            lock,
                            root: member.root,
                            environments: Array.fromNullishOr(context.options.environmentPath).map((template) => context.resolveOutput(template, member.root, member.name)),
                        })),
                    ),
                );
            },
            { concurrency: 'unbounded' },
        )).flat();
        const knownRoots = new Set(siblings.map(Struct.get('root')));

        const loadLock = Effect.fnUntraced(function* (lock: string) {
            const root = posix.dirname(lock);
            const rootManifest = posix.join(root, MANIFEST);
            const rootEntries = yield* UvWorkspace.settings(context, [rootManifest], lock);
            const uvWorkspace = yield* UvWorkspace.read(context, root);
            const { localPackages, members, outdatedReason } = uvWorkspace;
            const localRoots = new Set(Record.values(localPackages));
            const projects = Array.dedupeWith([...members, { name: context.readProjectName(root), id: uvWorkspace.id, root }], (a, b) => a.root === b.root);
            const projectRoots = projects.map(Struct.get('root'));
            const configFolders = new Set([...projectRoots.flatMap(NxWorkspace.ancestorsOrSelf), ...localRoots]);
            const configFiles = settingPaths.filter((file) => file !== rootManifest && CONFIGS.has(posix.basename(file)) && configFolders.has(posix.dirname(file)));
            const tables = new Map([...rootEntries, ...(yield* UvWorkspace.settings(context, configFiles, lock))]);
            const rootParsed = tables.get(rootManifest)?.doc;
            const { environments = [], conflicts, index = [] } = rootParsed?.tool?.uv ?? {};
            const declaredTargets = Array.getSomes(environments.map((entry) => Option.map(NxWorkspace.platform(entry), (platform) => ({ platform, arch: Option.getOrUndefined(NxWorkspace.architecture(entry)) }))));
            const targets = Array.dedupeWith(declaredTargets, (a, b) => a.platform === b.platform && a.arch === b.arch);
            const platforms = Array.dedupe(targets.map(Struct.get('platform')));
            const rootName = context.readProjectName(root, projects.find((project) => project.root === root)?.name);
            const rootEnvironments = UndefinedOr.map(context.options.environmentPath, (template) => context.resolveOutput(template, root, rootName));
            const manifests = Record.map(localPackages, (folder, id) => {
                const { doc, builds = [], hooked = false } = tables.get(posix.join(folder, MANIFEST)) ?? {};
                const hatch = doc?.tool?.hatch?.build;
                const pureBackend = PURE_BACKENDS.test(doc?.['build-system']?.['build-backend'] ?? '');
                const cacheKeys = (doc?.tool?.uv?.['cache-keys'] ?? []).map((key) => (Predicate.isString(key) ? { file: key, env: undefined } : key));
                const stubsOnly = (doc?.project?.classifiers ?? []).includes('Typing :: Stubs Only');
                return {
                    project: doc?.project,
                    builds,
                    cacheKeys: [
                        ...cacheKeys
                            .flatMap(({ file }) => Array.fromNullishOr(file))
                            .map((glob) => posix.join(folder, glob))
                            .filter(NxWorkspace.isContained)
                            .map((glob) => NxWorkspace.fileset('.', glob)),
                        ...cacheKeys.flatMap(({ env }) => Array.fromNullishOr(env)).map((env) => ({ env })),
                    ],
                    pure: !hooked && pureBackend,
                    compiles: uvWorkspace.resolution[id]?.source?.virtual === undefined && (!pureBackend || (hooked && !stubsOnly)),
                    editables: (hatch?.['dev-mode-dirs'] ?? []).map((d) => context.relativize(resolve(context.workspaceRoot, folder, d))).filter(NxWorkspace.isWorkspacePath),
                };
            });
            const anyLocalCompiles = Record.values(manifests).some(Struct.get('compiles'));
            const providers = Map.groupBy(
                Record.toEntries(uvWorkspace.resolution).flatMap(([id, { name }]) => (name === undefined || id in localPackages ? [] : [{ id, name }])),
                Struct.get('name'),
            );
            const manifestOwners = new Set(settingPaths.filter((file) => hostedFiles.has(posix.basename(file))).flatMap((file) => Array.fromNullishOr(NxWorkspace.ancestors(file).find((f) => localRoots.has(f)))));
            const hosts = new Set(Record.keys(Record.filter(localPackages, (folder) => manifestOwners.has(folder))));
            const rootGroups = projects.filter((project) => project.root === root).flatMap(({ id }) => uvWorkspace.groups(id));
            const workspaceGroups = projects.flatMap(({ id }) => uvWorkspace.groups(id));
            const groupClosures = new Map<string, ReadonlySet<string>>();
            const memberRoots = new Set(members.map(Struct.get('root')));
            const parents = new Set(projectRoots.flatMap(NxWorkspace.ancestors));
            const publishIndex = flag('--index', index.find((r) => r['publish-url'] !== undefined)?.name);
            const rootRange = rootParsed?.project?.['requires-python'];
            const installations = yield* uvWorkspace.installations(join(context.workspaceRoot, root), targets, UvWorkspace.python(rootRange));
            const interpreter = ['uv', 'python', 'find', '--project', root, '--system', ...Option.toArray(context.env('UV_PYTHON'))].map(quoteShellArg).join(' ');
            const interpreterInputs = [...['.python-version', '.python-versions', 'uv.toml'].map((f) => NxWorkspace.fileset(root, f)), { runtime: `${interpreter} --show-version` }];
            const frozenInputs = [NxWorkspace.fileset(lock), ...interpreterInputs];
            const lockedInputs = [...Array.dedupe([...projectRoots, ...localRoots]).map((d) => NxWorkspace.fileset(d, MANIFEST)), ...RESOLUTION.map((name) => ({ env: name })), { runtime: 'uv --color never --project . self version --short' }, ...frozenInputs];
            const localNames = (ids: Iterable<string>, nameFor: (d: string, dist: string) => string = (_, dist) => dist) => Array.dedupe([...ids].flatMap((id) => Option.zipWith(Record.get(localPackages, id), Option.fromUndefinedOr(uvWorkspace.resolution[id]?.name), nameFor).pipe(Option.toArray))).toSorted();

            const separateRoots = [...siblings.filter((other) => other.lock !== lock && !projectRoots.includes(other.root)).map(Struct.get('root')), ...configRoots.filter((configRoot) => configRoot !== root), ...siblings.flatMap(Struct.get('environments'))];
            const outermostProjects = outermostRoots([root, ...projectRoots]);
            const sourceGlobs = [posix.join(escapeGlob(root), '**', '*.py.lock'), ...outermostProjects.map((projectRoot) => posix.join(escapeGlob(projectRoot), '**', '*.{py,pyi}'))];
            const [scriptLocks = [], ...sourceFiles] = yield* context.glob(sourceGlobs);
            const pythonFiles = sourceFiles.flat();
            const linkOf = (project: (typeof projects)[number]) => Array.head((manifests[project.id]?.editables ?? []).flatMap((base) => editablesOf(base).targets.flatMap(({ rel, link }) => (rel === project.root ? [{ base, link }] : []))));
            const definitions = projects.map((member) => {
                const excludedRoots = outermostRoots(separateRoots.filter((folder) => folder !== member.root && NxWorkspace.isContained(posix.relative(member.root, folder))));
                const excludedFolders = new Set(excludedRoots);
                const ownFiles = pythonFiles.filter((file) => NxWorkspace.isContained(posix.relative(member.root, file)));
                const pkg = uvWorkspace.resolution[member.id];
                const ownGroups = uvWorkspace.groups(member.id);
                const isUvRoot = member.root === root;
                const ancestors = NxWorkspace.ancestorsOrSelf(member.root);
                const entryIds = [member.id, ...(isUvRoot ? members.map(Struct.get('id')) : [])].flatMap((id) => uvWorkspace.extras(id));
                const declaredClosure = uvWorkspace.directDependencies(entryIds);
                const settings = (tool: keyof typeof SETTINGS) =>
                    Array.findFirst(Array.cartesian(ancestors, Record.toEntries<string, readonly string[]>(SETTINGS[tool])), ([directory, [file, keys]]) =>
                        Option.map(Option.fromUndefinedOr(keys.reduce<unknown>((h, k) => (Predicate.hasProperty(h, k) ? h[k] : undefined), tables.get(posix.join(directory, file))?.table)), (table) => ({ directory, table })),
                    );
                const pytestSettings = settings('pytest').pipe(
                    Option.flatMap(({ table }) => decodePytest(table)),
                    Option.map(({ pytest, ini_options, ...topLevel }) => ({ ...pytest, ...ini_options, ...topLevel })),
                );
                const patterns = pytestSettings.pipe(Option.flatMapNullishOr(Struct.get('python_files')), Option.match({ onNone: () => ['test_*.py', '*_test.py'], onSome: (h) => (Predicate.isString(h) ? h.split(/\s+/v).filter(String.isNonEmpty) : h) }));
                const { classifiers = [], dynamic = [], scripts = {}, 'gui-scripts': guiScripts = {}, version, 'requires-python': range = rootRange } = manifests[member.id]?.project ?? {};
                const packaged = pkg?.source?.directory !== undefined || pkg?.source?.editable !== undefined;
                const versioned = packaged && version !== undefined && !dynamic.includes('version');
                const resolvePath = (tpl: string | undefined) => UndefinedOr.map(tpl, (template) => context.resolveOutput(template, member.root, member.name));
                const outputPath = resolvePath(context.options.outputPath);
                const environmentPath = resolvePath(context.options.environmentPath);
                const folder = outputPath ?? posix.join(root, 'dist');
                const distribution = `${member.name.replaceAll('-', '_')}-${pkg?.version ?? '*'}`;
                const exclusions = [folder, ...Array.fromNullishOr(environmentPath)].flatMap((path) => (NxWorkspace.ancestorsOrSelf(path).includes(member.root) ? [exclude(path)] : []));
                const projectFiles = ['{projectRoot}/**/*', ...exclusions];
                const python = flag('--python-version', UvWorkspace.python(range));
                const projectName = context.readProjectName(member.root, member.name);
                const cachePath = (tool: string, project = projectName) => posix.join(context.cacheRoot, tool, 'nx', NxWorkspace.slug(project));
                const leaves = memberRoots.has(member.root) && !parents.has(member.root) ? [member.root] : [];
                const others = isUvRoot ? projects.filter((o) => o.root !== member.root) : [];
                const otherRoots = new Set(others.map(Struct.get('root')));
                const namedInput = context.namedInput(member.root);
                const environment = (tool: string, { matches = PYTHON, groupName, pooled = false, alone = false }: { readonly matches?: readonly string[]; readonly groupName?: string; readonly pooled?: boolean; readonly alone?: boolean } = {}) =>
                    Option.gen(function* () {
                        const toolPackages = new Set((yield* Option.fromUndefinedOr(providers.get(tool))).map(Struct.get('id')));
                        const included = !declaredClosure.isDisjointFrom(toolPackages);
                        const eligible = [...ownGroups, ...rootGroups].filter((c) => (groupName === undefined ? c.name !== 'bench' : c.name === groupName));
                        const group =
                            eligible.find(({ id }) => uvWorkspace.dependencies(id).some((d) => toolPackages.has(d))) ?? (included && groupName === undefined ? undefined : eligible.find(({ id }) => !groupClosures.getOrInsertComputed(id, () => uvWorkspace.directDependencies([id])).isDisjointFrom(toolPackages)));
                        yield* (groupName === undefined && included) || group !== undefined ? Option.some(true) : Option.none();
                        const isAlone = alone && group !== undefined;
                        const sameNameGroups = group === undefined ? [] : workspaceGroups.filter(({ name }) => name === group.name).map(Struct.get('id'));
                        const spansGroups = !isAlone && (isUvRoot || ownGroups.some((r) => r.name === group?.name && r.id !== group.id));
                        const selectsAll = !isAlone && (spansGroups || (pooled && conflicts === undefined && group !== undefined && rootGroups.includes(group)));
                        const rootScoped = selectsAll || (isAlone && rootGroups.includes(group));
                        const groups = spansGroups ? sameNameGroups : Array.fromNullishOr(group?.id);
                        const selected = selectsAll ? [...projects.flatMap(({ id }) => uvWorkspace.extras(id)), ...sameNameGroups] : [...(isAlone ? [] : entryIds), ...groups];
                        const installed = installations(selected);
                        const localCompiles = anyLocalCompiles && [...uvWorkspace.reach(selected)].some((id) => manifests[id]?.compiles === true);
                        const compiled = localCompiles ? Array.dedupe([...installed.compiled, ...Array.match(platforms, { onEmpty: () => [...NxWorkspace.Platform.literals], onNonEmpty: Function.identity })]).toSorted() : installed.compiled;
                        const reachedLocals = isAlone ? Array.empty<string>() : [...uvWorkspace.reach([...entryIds, ...groups])];
                        const editables = Array.dedupe(reachedLocals.flatMap((id) => manifests[id]?.editables ?? [])).toSorted();
                        const resolvedTargets = editables.flatMap((dir) => editablesOf(dir).targets);
                        const dirInputs = Array.dedupe([...editables, ...resolvedTargets.filter((t) => t.isDir).map(Struct.get('rel'))])
                            .toSorted()
                            .flatMap(NxWorkspace.filesIn);
                        const fileInputs = Array.dedupe(resolvedTargets.filter((t) => !t.isDir).map(Struct.get('rel')))
                            .toSorted()
                            .map((f) => NxWorkspace.fileset(f));
                        const loads = Array.some<string>((k) => !k.endsWith('.plugins') || k === `${tool}.plugins`);
                        const pluginIds = groups
                            .flatMap((id) => uvWorkspace.dependencies(id))
                            .filter((id) => {
                                const d = manifests[id]?.project;
                                return (matches.includes(STUB_FILES) || !(d?.classifiers ?? []).includes('Typing :: Stubs Only')) && Array.match(Record.keys(d?.['entry-points'] ?? {}), { onEmpty: Function.constTrue, onNonEmpty: loads });
                            });
                        const localIds = reachedLocals.filter((id) => id in localPackages && uvWorkspace.resolution[id]?.source?.virtual === undefined);
                        const envFolder = rootScoped ? rootEnvironments : environmentPath;
                        return {
                            options: {
                                project: root,
                                selection: isAlone ? [...(rootGroups.includes(group) ? [] : ['--package', member.name]), '--only-group', group.name] : [...(selectsAll ? ['--all-packages'] : ['--package', member.name]), '--all-extras', '--no-default-groups', ...flag('--group', group?.name)],
                                ...(envFolder !== undefined && { environment: posix.join(envFolder, hashArray([root, ...installed.names])) }),
                                ...(compiled.length > 0 && { compiled }),
                            },
                            sharedEnvironment: rootScoped,
                            compiled,
                            includes: (name: string) => installed.names.includes(name),
                            importInputs: [...dirInputs, ...fileInputs],
                            localIds,
                            pluginIds,
                        };
                    });
                const toolTask = (
                    command: Array.NonEmptyReadonlyArray<string>,
                    {
                        executor = 'check',
                        technology = Array.headNonEmpty(command),
                        cwd = root,
                        weight = 1,
                        caches = Array.empty<string>(),
                        folders = leaves,
                        extraFiles = Array.empty<string>(),
                        place = (paths: readonly string[]): { readonly args: readonly string[]; readonly source?: string; readonly base?: string; readonly links?: Record.ReadonlyRecord<string, string> } => ({ args: paths }),
                        matches = PYTHON,
                        ignore = Array.empty<string>(),
                        inputGlobs = TYPED_SOURCES,
                        excludeGlobs = Array.empty<string>(),
                        configs = Array.empty<string>(),
                        variables = Array.empty<string>(),
                        env = Record.empty<string, string>(),
                        portable = false,
                        resolves = true,
                        strict = false,
                        scoped = false,
                        select = (globs: readonly string[]) => environment(Array.headNonEmpty(command), { matches: globs, pooled: true, alone: !resolves }),
                    } = {},
                ) =>
                    Option.gen(function* () {
                        yield* Option.liftPredicate(folders, Array.isReadonlyArrayNonEmpty);
                        const { options, sharedEnvironment, compiled, includes, importInputs, localIds, pluginIds } = yield* select(matches);
                        const matchers = matches.map((pattern) => Glob.make(pattern));
                        const ignored = ignore.map((pattern) => Glob.make(pattern));
                        yield* Array.findFirst([...extraFiles, ...(scoped ? pythonFiles.filter((file) => excludedFolders.isDisjointFrom(new Set(NxWorkspace.ancestors(file)))) : ownFiles)], (file) => {
                            const name = posix.basename(file);
                            return matchers.some((glob) => Glob.match(glob, name)) && !ignored.some((glob) => Glob.match(glob, name));
                        });
                        const dirs = scoped ? [cwd] : folders;
                        const configDirs = Array.dedupe([cwd, ...folders].flatMap(NxWorkspace.ancestorsOrSelf)).filter((configDir) => !otherRoots.has(configDir));
                        const baseInputs: NonNullable<TargetConfiguration['inputs']> = [
                            ...Array.cartesianWith(dirs, inputGlobs, (dir, p) => NxWorkspace.fileset(dir, '**', p)),
                            ...Array.cartesianWith(dirs, excludeGlobs, (dir, p) => `!${NxWorkspace.fileset(dir, '**', p)}`),
                            ...extraFiles.map((f) => NxWorkspace.fileset(f)),
                            ...exclusions,
                            ...(scoped ? outermostRoots([...otherRoots].filter((projectRoot) => NxWorkspace.isContained(posix.relative(member.root, projectRoot)))).map(exclude) : []),
                            ...Array.cartesianWith(configDirs, configs, NxWorkspace.fileset),
                            ...[...variables, ...(strict && !scoped && compiled.some((system) => system === process.platform) ? UvEnvironment.compilerVariables : [])].map((name) => ({ env: name })),
                            ...(portable ? [] : [context.platformInput]),
                            ...(strict ? lockedInputs : frozenInputs),
                            ...(scoped && others.length > 0 ? [{ input: 'default', projects: Array.dedupe(others.map((o) => context.readProjectName(o.root, o.name))).toSorted() }] : []),
                            ...(resolves ? [...importInputs, ...(scoped ? [] : [`^${namedInput}`])] : []),
                        ];
                        const scopedArgs = scoped ? excludedRoots.flatMap((excludedRoot) => ['--exclude', `./${Glob.escape(posix.relative(member.root, excludedRoot)).replaceAll(' ', globalThis.String.raw`\ `)}/`]) : [];
                        const { args, ...sourceOptions } = place([...folders, ...extraFiles].map((path) => NxWorkspace.relativize(cwd, path)));
                        const knownPlugins = resolves
                            ? localNames(
                                  pluginIds.filter((id) => Option.exists(Record.get(localPackages, id), (dependencyRoot) => knownRoots.has(dependencyRoot))),
                                  context.readProjectName,
                              ).filter((n) => n !== projectName)
                            : Array.empty<string>();
                        const unmanagedInputs = resolves
                            ? Array.dedupe(
                                  localIds.flatMap((id) =>
                                      Record.get(localPackages, id).pipe(
                                          Option.filter((dependencyRoot) => dependencyRoot !== member.root && !knownRoots.has(dependencyRoot)),
                                          Option.toArray,
                                      ),
                                  ),
                              )
                                  .toSorted()
                                  .flatMap(NxWorkspace.filesIn)
                            : Array.empty<string>();
                        return {
                            scoped,
                            includes,
                            environment: options,
                            cacheFolders: [...(sharedEnvironment ? [] : Array.fromNullishOr(options.environment)), ...caches],
                            sharedEnvs: sharedEnvironment ? Array.fromNullishOr(options.environment) : [],
                            row: {
                                technology,
                                target: {
                                    executor: context.executor(executor),
                                    cache: true,
                                    ...(weight > 1 && { weight }),
                                    options: { ...options, ...(strict && { locked: true }), cwd, command: [...command, ...args, ...scopedArgs], ...sourceOptions, ...(!Record.isEmptyRecord(env) && { env }) },
                                    inputs: Array.dedupe([
                                        ...baseInputs,
                                        ...unmanagedInputs,
                                        ...(knownPlugins.length > 0
                                            ? [
                                                  { input: namedInput, projects: [...knownPlugins] },
                                                  { input: namedInput, projects: [...knownPlugins], dependencies: true },
                                              ]
                                            : []),
                                        ...excludedRoots.map(exclude),
                                    ]),
                                    metadata: { help: Plugin.help(`uv run ${command.join(' ')} --help`) },
                                } satisfies TargetConfiguration,
                            },
                        };
                    });
                const reachedIds = [...uvWorkspace.reach([member.id])];
                const hosted = context.options.hostedManifests.some((m) => files.has(posix.join(member.root, m))) || reachedIds.some((id) => id !== member.id && hosts.has(id));
                const pytest = {
                    executor: 'run',
                    strict: true,
                    caches: [cachePath('pytest')],
                    folders: hosted ? [] : leaves,
                    inputGlobs: ['*'],
                    excludeGlobs: ['*.md'],
                    configs: [...Struct.keys(SETTINGS.pytest), 'conftest.py'],
                    variables: ['FONTCONFIG_FILE', 'PYTEST_ADDOPTS', 'PYTEST_PLUGINS', 'PYTEST_DISABLE_PLUGIN_AUTOLOAD'],
                };
                const tyFolders = isUvRoot ? outermostProjects : [];
                const placeLinks = (paths: readonly string[]) => {
                    const links = Record.fromEntries(projects.flatMap((project) => Option.toArray(Option.map(linkOf(project), ({ link }) => [NxWorkspace.relativize(root, link), NxWorkspace.relativize(root, project.root)] as const))));
                    const folders = Record.values(links);
                    const inside = folders.filter((path) => NxWorkspace.isContained(path));
                    const memberLevel = settings('ty').pipe(
                        Option.filter(({ directory }) => directory === root),
                        Option.flatMap(({ table }) => decodeTyRules(table)),
                        Option.flatMapNullishOr((rules) => rules[MEMBER_RULE] ?? rules.all),
                        Option.match({ onNone: () => '', onSome: (level) => `,${MEMBER_RULE}=${Formatter.formatJson(level)}` }),
                    );
                    const within = (roots: readonly string[], rules: string) => (roots.length > 0 ? [`{include=${Formatter.formatJson(roots.map((path) => posix.join(Glob.escape(path), '**')))},rules={${rules}}}`] : []);
                    const overrides = [
                        ...within(inside, `all="ignore"${memberLevel}`),
                        ...within(
                            Record.keys(links).filter((path) => NxWorkspace.isContained(path)),
                            `${MEMBER_RULE}="ignore"`,
                        ),
                    ];
                    return Record.isEmptyRecord(links) ? { args: paths } : { args: [...paths.filter((path) => inside.includes(path) || !folders.includes(path)), ...Record.keys(links), ...(overrides.length > 0 ? ['--config', `overrides=[${overrides.join(',')}]`] : [])], links };
                };
                const startOf = (tool: keyof typeof SETTINGS) => Option.match(settings(tool), { onNone: () => (NxWorkspace.isContained(posix.relative(root, member.root)) ? root : member.root), onSome: Struct.get('directory') });
                const mypyRoot = startOf('mypy');
                const mypySettings = settings('mypy').pipe(Option.flatMap(({ table }) => decodeMypy(table)));
                const mypyWorkers = workerOverride.pipe(
                    Option.orElse(() => Option.flatMapNullishOr(mypySettings, Struct.get('num_workers'))),
                    Option.match({ onNone: () => 1, onSome: (n) => (n === 'auto' ? Number.min(context.cores, MAX_AUTO_WORKERS) : Number.max(1, n)) }),
                );
                const ignoresImports = mypySettings.pipe(
                    Option.flatMapNullishOr(Struct.get('disable_error_code')),
                    Option.exists((codes) => (Predicate.isString(codes) ? codes.split(/[\s,]+/v) : codes).some((code) => code === 'import' || code === 'import-not-found')),
                );
                const placement = linkOf(member).pipe(
                    Option.map(({ base, link }): { readonly source: string; readonly base?: string } => ({ source: NxWorkspace.relativize(mypyRoot, link), base: NxWorkspace.relativize(mypyRoot, base) })),
                    Option.orElse(() => Option.liftPredicate({ source: NxWorkspace.relativize(mypyRoot, member.root) }, ({ source }) => !packaged && source.split('/').every((part) => IMPORTABLE.test(part)))),
                );
                const mypyOptions = {
                    cwd: Option.match(placement, { onNone: () => (ownFiles.includes(posix.join(member.root, '__init__.py')) ? posix.dirname(member.root) : member.root), onSome: () => mypyRoot }),
                    configs: Struct.keys(SETTINGS.mypy),
                    variables: ['MYPYPATH'],
                    portable: Option.exists(mypySettings, ({ platform }) => platform !== undefined),
                    place: (paths: readonly string[]) => Option.match(placement, { onNone: () => ({ args: paths }), onSome: (sourceOptions) => ({ args: [], ...sourceOptions }) }),
                };
                const checkTasks = Array.getSomes([
                    ...Array.match(platforms, { onEmpty: () => [{ technology: 'ty', targeted: Array.empty<string>() }], onNonEmpty: Array.map((platform) => ({ technology: `ty-${platform}`, targeted: ['--python-platform', platform] })) }).map(({ technology, targeted }) =>
                        toolTask(['ty', 'check', ...targeted], {
                            technology,
                            weight: 5,
                            folders: tyFolders,
                            extraFiles: Array.dedupe(context.options.typeCheckFiles?.[root] ?? []),
                            place: placeLinks,
                            configs: Struct.keys(SETTINGS.ty),
                            inputGlobs: [...TYPED_SOURCES, MANIFEST, '.ignore', '.gitignore'],
                            variables: ['PYTHONPATH', 'TY_CONFIG_FILE', 'TY_UV', 'UV'],
                            env: { UV_LOCKED: 'true', UV_FROZEN: 'false' },
                            strict: true,
                            scoped: true,
                        }),
                    ),
                    toolTask(['mypy', ...(Option.isSome(placement) ? ['--explicit-package-bases'] : []), ...python, '--cache-dir', NxWorkspace.relativize(mypyOptions.cwd, cachePath('mypy', rootName))], {
                        ...mypyOptions,
                        weight: mypyWorkers,
                        select: (matches) => environment('mypy', { matches, pooled: ignoresImports }),
                    }),
                    toolTask(
                        [
                            'refurb',
                            ...settings('refurb').pipe(
                                Option.toArray,
                                Array.flatMap(({ directory }) => ['--config-file', NxWorkspace.relativize(mypyOptions.cwd, posix.join(directory, MANIFEST))]),
                            ),
                            ...python,
                        ],
                        { ...mypyOptions, env: { MYPY_CACHE_DIR: devNull, [MYPY_WORKERS]: '0' } },
                    ),
                    toolTask(['vulture'], { cwd: startOf('vulture'), matches: ['*.py'], inputGlobs: ['*.py'], configs: [MANIFEST], portable: true, resolves: false }),
                ]);
                const benchmark = { ...pytest, matches: ['bench_*.py'], select: (matches: readonly string[]) => environment('pytest-benchmark', { matches, groupName: 'bench' }) };
                const tasks = {
                    test: toolTask(['pytest'], {
                        ...pytest,
                        place: (f) => ({ args: [...f, '-o', `cache_dir=${posix.join('$NX_WORKSPACE_ROOT', cachePath('pytest'))}`, ...f.flatMap((path) => Array.cartesianWith(['', '*'], benchmark.matches, (n, pattern) => `--ignore-glob=${posix.join(path.replaceAll(/[*?\[]/gv, '[$&]'), n, pattern)}`))] }),
                        matches: patterns,
                        ignore: benchmark.matches,
                        select: (matches) => Option.orElse(environment('pytest', { matches, groupName: 'test' }), () => environment('pytest', { matches })),
                    }),
                    bench: toolTask(['pytest'], benchmark),
                };
                const suites = Array.getSomes(Record.values(tasks));
                const cacheFolders = member.root === shallowest ? [...Array.fromNullishOr(environmentPath), ...['mypy', 'pytest'].map((tool) => posix.join(context.cacheRoot, tool, 'nx'))] : [...(isUvRoot ? [cachePath('mypy')] : []), ...[...checkTasks, ...suites].flatMap(Struct.get('cacheFolders'))];
                const cachePatterns = [...leaves.map((l) => posix.join(Glob.escape(l), '**', '__pycache__')), ...(isUvRoot && environmentPath === undefined ? [Glob.escape(posix.join(member.root, '.venv'))] : []), ...Array.dedupe(cacheFolders).map((path) => Glob.escape(path))];
                const clean = { ...(packaged && outputPath !== undefined && { patterns: [Glob.escape(outputPath)] }), cachePatterns };
                const dependencyProjects = Array.dedupe(
                    uvWorkspace
                        .extras(member.id)
                        .flatMap((id) => uvWorkspace.dependencies(id))
                        .flatMap((id) => Array.fromNullishOr(localPackages[id])),
                )
                    .filter((dependencyRoot) => dependencyRoot !== member.root && knownRoots.has(dependencyRoot))
                    .map(NxWorkspace.projectSelector);
                const checkTargets = [
                    ...(isUvRoot
                        ? [{ technology: 'uv', target: { executor: context.nxExecutor('run'), cache: true, options: { commands: [{ command: ['uv', 'lock', '--check', '--project', '.'], cwd: root }] }, inputs: lockedInputs, metadata: { help: Plugin.help('uv lock --help', '--offline') } } satisfies TargetConfiguration }]
                        : []),
                    ...checkTasks.map(Struct.get('row')),
                ].map((row) => ({ verb: 'check', merge: true, ...row }));
                const ownerChecks = isUvRoot ? checkTasks.filter(Struct.get('scoped')).map(({ row: { technology } }) => context.targetName('check', technology)) : Array.empty<string>();
                const upgrade = isUvRoot
                    ? [
                          context.upgrade({
                              options: {
                                  cwd: member.root,
                                  commands: Array.map(
                                      Array.prepend(
                                          scriptLocks.filter((lockFile) => excludedFolders.isDisjointFrom(new Set(NxWorkspace.ancestors(lockFile)))).map((lockFile) => ['--no-config', '--script', posix.relative(member.root, posix.format(Struct.pick(posix.parse(lockFile), ['dir', 'name'])))]),
                                          ['--project', '.'],
                                      ),
                                      (selected) => ({ apply: Array.make('uv', 'lock', '--upgrade', ...selected), preview: Array.make('uv', 'lock', '--upgrade', ...selected, '--dry-run') }),
                                  ),
                              },
                              inputs: lockedInputs,
                              help: 'uv lock --help',
                          }),
                      ]
                    : [];
                const { builds = [], cacheKeys = [], pure = false, compiles = false } = manifests[member.id] ?? {};
                const isRunning = (target: string) => Option.contains(NxWorkspace.platform(target), process.platform) && Option.contains(NxWorkspace.architecture(target), process.arch);
                const buildable = builds.filter(({ platforms: named }) => named.length === 0 || named.some(isRunning));
                const systems = Array.dedupe(builds.flatMap(Struct.get('platforms')));
                const wheelBuild = Array.make('uv', 'build', '--project', '.', '--package', member.name, '--no-sources', '--no-create-gitignore', ...flag('--python', range), '--out-dir', posix.relative(root, folder));
                const platformWheel = [...wheelBuild, '--wheel'];
                const released = Array.dedupe(Array.getSomes(systems.map(NxWorkspace.platform)));
                const packed = buildable.map((build) => {
                    const configuration = Predicate.isString(build.configuration) ? build.configuration : build.configuration?.[process.platform];
                    return { ...(configuration !== undefined && { configuration }), projects: [...build.projects], target: context.targetName('build') };
                });
                const build = packaged
                    ? [
                          {
                              verb: 'build',
                              release: versioned,
                              ...(released.length > 0 && { configurations: { release: released } }),
                              target: {
                                  ...(systems.some(isRunning)
                                      ? { executor: context.nxExecutor('run'), options: { commands: [wheelBuild, platformWheel], cwd: root }, configurations: { release: systems.slice(0, 1).some(isRunning) ? {} : { commands: [platformWheel] } } }
                                      : { executor: 'nx:run-commands', options: { command: wheelBuild, cwd: root }, ...(released.length > 0 && { configurations: { release: {} } }) }),
                                  cache: true,
                                  ...(packed.length > 0 && { dependsOn: packed }),
                                  inputs: [
                                      ...projectFiles,
                                      ...cacheKeys,
                                      ...(packed.length > 0 ? [{ dependentTasksOutputFiles: '**/*' }] : []),
                                      ...(isUvRoot ? [] : [NxWorkspace.fileset(root, MANIFEST)]),
                                      ...(pure ? [] : [...interpreterInputs, context.platformInput, ...(compiles ? UvEnvironment.compilerVariables.map((name) => ({ env: name })) : [])]),
                                  ],
                                  outputs: [`${distribution}.tar.gz`, `${distribution}-*.whl`].map((file) => NxWorkspace.fileset(folder, file)),
                                  metadata: { help: Plugin.help('uv build --help', '--wheel') },
                              } satisfies TargetConfiguration,
                          },
                      ]
                    : [];
                const source = posix.relative(root, member.root) || '.';
                const pins = posix.join(posix.relative(root, folder), 'requirements.txt');
                const builtNames = localNames(reachedIds);
                const install =
                    packaged && !Record.isEmptyRecord({ ...scripts, ...guiScripts })
                        ? [
                              {
                                  verb: 'install',
                                  local: true,
                                  target: {
                                      executor: context.nxExecutor('run'),
                                      weight: reachedIds.some((id) => manifests[id]?.compiles === true) ? context.cores : Number.clamp(builtNames.length, { minimum: 1, maximum: context.cores }),
                                      options: {
                                          commands: [
                                              { command: ['uv', '--color', 'never', 'export', '--locked', '--project', '.', '--package', member.name, '--no-default-groups', '--no-emit-project', '--no-editable', '--no-hashes', '--quiet', '--output-file', pins], forwardAllArgs: false },
                                              ['uv', 'tool', 'install', '--with-requirements', pins, ...builtNames.flatMap((name) => ['--reinstall-package', name]), ...flag('--python', range), source.includes('/') || source === '.' ? source : `./${source}`],
                                          ],
                                          cwd: root,
                                      },
                                      inputs: [...projectFiles, `^${namedInput}`, ...lockedInputs],
                                      metadata: { description: 'Installs the member scripts at the versions uv.lock pins', help: Plugin.help('uv tool install --help', '--editable') },
                                  } satisfies TargetConfiguration,
                              },
                          ]
                        : [];
                const publishCommand = (preview: readonly string[]) => Array.make('uv', '--project', root, 'publish', ...preview, ...publishIndex, '{args.file}');
                const publish =
                    versioned && !dynamic.includes('classifiers') && !classifiers.some((name) => name.startsWith('Private ::'))
                        ? [context.publish({ dependsOn: [context.targetName('build')], files: ['**/*.whl', '**/*.tar.gz'], options: { commands: [publishCommand([])], preview: [publishCommand(['--dry-run'])] }, help: 'uv publish --help' })]
                        : [];
                const isHostHarness = hosts.has(member.id);
                const test = Option.toArray(tasks.test).map(({ includes, row: { target } }) => {
                    const flags = [...(includes('hypothesis') ? ['--hypothesis-seed'] : []), ...(includes('pytest-randomly') ? ['--randomly-seed'] : [])];
                    return { verb: isHostHarness ? 'test-host' : 'test', ...(platforms.length > 0 && { platforms }), ...(flags.length > 0 && { randomSeed: { flags } }), target: { ...target, ...(isHostHarness && { cache: false, parallelism: false }) } };
                });
                const bench = Option.toArray(tasks.bench).map((task) =>
                    Plugin.bench(context, {
                        inputs: task.row.target.inputs,
                        options: {
                            ...task.environment,
                            locked: true,
                            targets: leaves.map((leaf) => NxWorkspace.relativize(root, leaf)),
                            cacheDir: cachePath('pytest'),
                            ...(Option.exists(pytestSettings, ({ timeout }) => timeout !== undefined) && { timeoutPlugin: true }),
                            outputPath: resolvePath(context.options.benchmarkPath) ?? posix.join(root, '.benchmarks'),
                            suite: member.name,
                        },
                        help: 'uv run pytest --help',
                    }),
                );
                return {
                    root: member.root,
                    ownerChecks,
                    sharedEnvs: [...checkTasks, ...suites].flatMap(Struct.get('sharedEnvs')),
                    checks: checkTargets.length > 0,
                    clean,
                    project: {
                        name: projectName,
                        ...(versioned && { release: { version: { versionActionsOptions: { lock } } } }),
                        ...(dependencyProjects.length + builds.length > 0 && { implicitDependencies: Array.dedupe([...dependencyProjects, ...builds.flatMap(Struct.get('projects'))]) }),
                        targets: [...checkTargets, ...upgrade, ...build, ...install, ...publish, ...test, ...bench],
                    },
                };
            });
            const ownerDependencies = definitions.flatMap(Struct.get('ownerChecks')).map((target) => ({ projects: [NxWorkspace.projectSelector(root)], target }));
            const sharedPatterns = root === shallowest ? [] : Array.dedupe(definitions.flatMap(Struct.get('sharedEnvs'))).map((path) => Glob.escape(path));
            return {
                sources: [posix.join(root, 'uv.toml'), ...tables.keys()].map(escapeGlob),
                listings: [`**/${posix.basename(lock)}`, settingFiles, ...sourceGlobs],
                installed: Record.values(manifests).flatMap(({ editables }) => editables.flatMap((dir) => editablesOf(dir).tracked)),
                environment: ['UV_*', MYPY_WORKERS],
                executables: ['uv'],
                warnings: Array.fromNullishOr(outdatedReason).map((reason) => `no checker, test, or build target from ${lock}: ${reason}`),
                projects: Record.fromIterableWith(definitions, (definition) => {
                    const {
                        checks,
                        clean: { cachePatterns, ...clean },
                        project,
                    } = definition;
                    const patterns = Array.dedupe([...cachePatterns, ...(definition.root === root ? sharedPatterns : [])]);
                    const ownerChecksTarget = definition.root !== root && checks && ownerDependencies.length > 0 ? [{ name: context.targetName('check'), technology: null, target: { dependsOn: ['...', ...ownerDependencies] } satisfies TargetConfiguration }] : [];
                    const cleanOptions = { ...clean, ...(patterns.length > 0 && { cachePatterns: patterns }) };
                    return [definition.root, { ...project, targets: [...project.targets, ...ownerChecksTarget], ...(Struct.keys(cleanOptions).length > 0 && { clean: cleanOptions }) }] as const;
                }),
            };
        });
        return loadLock;
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
