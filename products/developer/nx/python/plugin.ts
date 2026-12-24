import { globSync, lstatSync, readlinkSync, realpathSync, statSync } from 'node:fs';
import { devNull } from 'node:os';
import { basename, dirname, join, posix, resolve } from 'node:path';
import process from 'node:process';
import { escapeGlob, hashArray, type TargetConfiguration } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, FileSystem, Function, Glob, Number, Option, Order, Predicate, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';
import { Ini, Toml } from 'effect/encoding';
import { Environment } from '#/environment';
import { UvWorkspace } from '#/workspace';

// --- [VALUES] --------------------------------------------------------------------------

const MANIFEST = 'pyproject.toml';
const SETTINGS = {
    mypy: { 'mypy.ini': ['mypy'], '.mypy.ini': ['mypy'], [MANIFEST]: ['tool', 'mypy'], 'setup.cfg': ['mypy'] },
    pytest: { 'pytest.toml': [], '.pytest.toml': [], 'pytest.ini': [], '.pytest.ini': [], [MANIFEST]: ['tool', 'pytest'], 'tox.ini': ['pytest'], 'setup.cfg': ['tool:pytest'] },
    refurb: { [MANIFEST]: ['tool', 'refurb'] },
    vulture: { [MANIFEST]: ['tool', 'vulture'] },
} as const satisfies Record<string, Record.ReadonlyRecord<string, readonly string[]>>;
const CONFIGS: ReadonlySet<string> = new Set(Record.values(SETTINGS).flatMap(Struct.keys));
const STUBS = '*.pyi';
const PYTHON: readonly string[] = ['*.py', STUBS];
const TYPED_SOURCES = [...PYTHON, 'py.typed'];
const IMPORTABLE = /^[\p{ID_Start}_]\p{ID_Continue}*(?:-stubs)?$/v;
const MAX_AUTO_WORKERS = 8;
const MYPY_WORKERS = 'MYPY_NUM_WORKERS';
const LOCKED_ENV = { UV_LOCKED: 'true', UV_FROZEN: 'false' } as const;
const RESOLUTION = ['UV_CONFIG_FILE', 'UV_DEFAULT_INDEX', 'UV_EXCLUDE_NEWER', 'UV_INDEX', 'UV_NO_CONFIG', 'UV_PRERELEASE', 'UV_PREVIEW_FEATURES', 'UV_RESOLUTION'];
const PURE_BACKENDS = /^(?:flit_core|hatchling|uv_build)(?:\.|$)/v;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PYPROJECT]

const strings = Schema.Array(Schema.String);
const emptyStrings = strings.pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));
const Patterns = Schema.Struct({ python_files: Schema.Union([Schema.String, strings]).pipe(Schema.optionalKey), timeout: Schema.optionalKey(Schema.Unknown) });
const PytestSettings = Patterns.mapFields(Struct.assign({ ini_options: Schema.optionalKey(Patterns), pytest: Schema.optionalKey(Patterns) }));
const StringMap = Schema.Record(Schema.String, Schema.String);
const ProjectTable = Schema.Struct({
    ...Struct.Record(['name', 'version', 'requires-python'] as const, Schema.optionalKey(Schema.String)),
    ...Struct.Record(['classifiers', 'dynamic'] as const, Schema.optionalKey(strings)),
    ...Struct.Record(['scripts', 'gui-scripts'] as const, Schema.optionalKey(StringMap)),
    'entry-points': Schema.Record(Schema.String, StringMap).pipe(Schema.optionalKey),
});
const UvTool = Schema.Struct({
    workspace: Schema.Struct({ members: emptyStrings, exclude: emptyStrings }).pipe(Schema.optionalKey),
    environments: emptyStrings,
    conflicts: Schema.optionalKey(Schema.Unknown),
    index: Schema.Struct({ name: Schema.optionalKey(Schema.String), 'publish-url': Schema.optionalKey(Schema.String) }).pipe(Schema.Array, Schema.optionalKey),
});
const Hooked = Schema.Struct({ hooks: Schema.optionalKey(Schema.Unknown) });
const HatchTool = Schema.Struct({ build: Schema.Struct({ ...Hooked.fields, 'dev-mode-dirs': Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey), targets: Schema.Record(Schema.String, Hooked).pipe(Schema.optionalKey) }).pipe(Schema.optionalKey) });
const Pyproject = Schema.Struct({ project: Schema.optionalKey(ProjectTable), 'build-system': Schema.optionalKey(Schema.Struct({ 'build-backend': Schema.optionalKey(Schema.String) })), tool: Schema.Struct({ uv: Schema.optionalKey(UvTool), hatch: Schema.optionalKey(HatchTool) }).pipe(Schema.optionalKey) });
const MypyWorkers = Schema.Union([Schema.Literal('auto'), Schema.Int, Schema.FiniteFromString.check(Schema.isInt())]);
const MypySettings = Schema.Struct({ platform: Schema.optionalKey(Schema.String), disable_error_code: Schema.Union([strings, Schema.String]).pipe(Schema.optionalKey), num_workers: Schema.optionalKey(MypyWorkers) });

const decodePyproject = Schema.decodeUnknownOption(Pyproject);
const decodePytest = Schema.decodeUnknownOption(PytestSettings);
const decodeMypy = Schema.decodeUnknownOption(MypySettings);
const decodeMypyWorkers = Schema.decodeUnknownOption(MypyWorkers);

// --- [OPTIONS]

const Options = Schema.Struct({
    ...Struct.Record(['outputPath', 'environmentPath', 'benchmarkPath'], Schema.optionalKey(Schema.NonEmptyString)),
    hostedManifests: Schema.Array(Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    typeCheckFiles: Schema.Record(Schema.NonEmptyString, Schema.Array(Schema.NonEmptyString)).pipe(Schema.optionalKey),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const flag = (name: string, value: string | undefined): readonly string[] => (value === undefined ? [] : [name, value]);
const excluding = (at: string) => `!${NxWorkspace.fileset(at, '**', '*')}`;
const outermostRoots = (roots: readonly string[]) => {
    const distinct = new Set(roots);
    return [...distinct].filter((at) => distinct.isDisjointFrom(new Set(NxWorkspace.ancestors(at))));
};
const resolveEditableTargets = (workspaceRoot: string, dir: string) => {
    const at = join(workspaceRoot, dir);
    const stat = lstatSync(at, { throwIfNoEntry: false });
    const links = stat?.isDirectory() === true ? globSync('**/*', { cwd: at, withFileTypes: true }).flatMap((entry) => (entry.isSymbolicLink() ? [join(entry.parentPath, entry.name)] : [])) : Array.fromNullishOr(stat?.isSymbolicLink() === true ? at : null);
    return links.flatMap((link) => {
        const target = UndefinedOr.liftThrowable((entry: string) => realpathSync(entry))(link) ?? resolve(dirname(link), readlinkSync(link));
        const rel = NxWorkspace.relativize(workspaceRoot, target);
        return NxWorkspace.isWorkspacePath(rel) ? [{ rel, link: NxWorkspace.relativize(workspaceRoot, link), isDir: statSync(target, { throwIfNoEntry: false })?.isDirectory() === true }] : [];
    });
};
const parseManyWith = (fs: FileSystem.FileSystem, workspaceRoot: string, fileList: readonly string[], lock: string) =>
    Effect.validate(
        fileList,
        (file) =>
            fs.readFileString(join(workspaceRoot, file)).pipe(
                Effect.flatMap((t) => (posix.extname(file) === '.toml' ? Effect.fromResult(Toml.parse(t)) : Effect.succeed(Ini.parse(t)))),
                Effect.mapBoth({ onFailure: (cause) => ({ file, cause }), onSuccess: (table) => [file, table] as const }),
            ),
        { concurrency: 'unbounded' },
    ).pipe(Effect.mapError((failures) => NxError.of({ _tag: 'Undecodable', files: Array.map(failures, Struct.get('file')) }, lock, failures.map(Struct.get('cause')))));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/uv.lock',
    options: Options,
    technology: 'python',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (_missed, context) {
        const fs = yield* FileSystem.FileSystem;
        const configRoots = context.configFiles.map(posix.dirname);
        const [shallowest = '.'] = Array.sortWith(configRoots, (at) => NxWorkspace.ancestors(at).length, Order.Number);
        const workerOverride = context.env(MYPY_WORKERS).pipe(Option.flatMap(decodeMypyWorkers));
        const hostedFiles = new Set(context.options.hostedManifests);
        const editableCache = new Map<string, ReturnType<typeof resolveEditableTargets>>();
        const dirName = (dir: string) => basename(join(context.workspaceRoot, dir));

        const generatedAt = (root: string, name: string) => [context.options.environmentPath, context.options.outputPath].flatMap((template) => Array.fromNullishOr(template).map((at) => context.resolveOutput(at, root, name)));
        const siblings = (yield* Effect.forEach(
            context.configFiles,
            (lock) => {
                const root = posix.dirname(lock);
                return UvWorkspace.read(context, root).pipe(
                    Effect.map(({ members }) => members),
                    Effect.orElseSucceed(() => []),
                    Effect.map((members) => Array.dedupeWith([...members, { name: dirName(root), root }], (a, b) => a.root === b.root).map((member) => ({ lock, root: member.root, generated: generatedAt(member.root, member.name) }))),
                );
            },
            { concurrency: 'unbounded' },
        )).flat();

        const loadLock = Effect.fnUntraced(function* (lock: string) {
            const root = posix.dirname(lock);
            const rootManifest = posix.join(root, MANIFEST);
            const rootEntries = yield* parseManyWith(fs, context.workspaceRoot, [rootManifest], lock);
            const locked = yield* UvWorkspace.read(context, root);
            const { locals } = locked;
            const rootParsed = Option.getOrUndefined(decodePyproject(rootEntries[0]?.[1]));
            const { members: memberGlobs = [], exclude = [] } = rootParsed?.tool?.uv?.workspace ?? {};
            const { environments = [], conflicts, index = [] } = rootParsed?.tool?.uv ?? {};
            const declaredTargets = Array.filterMap(environments, (entry) =>
                NxWorkspace.platform(entry).pipe(
                    Option.map((platform) => ({ platform, arch: Option.getOrUndefined(NxWorkspace.architecture(entry)) })),
                    Result.fromOption(Function.constVoid),
                ),
            );
            const targets = Array.dedupeWith(declaredTargets, (a, b) => a.platform === b.platform && a.arch === b.arch);
            const platforms = Array.dedupe(targets.map(Struct.get('platform')));
            const memberPatterns = memberGlobs.map((p) => posix.normalize(posix.join(root, p, MANIFEST)));
            const memberExcludes = exclude.flatMap((p) => {
                const norm = posix.normalize(posix.join(root, p));
                return [norm, posix.join(norm, '**')];
            });
            const matched = memberPatterns.length === 0 ? [] : (yield* context.glob(memberPatterns, memberExcludes)).flat().filter(NxWorkspace.isWorkspacePath);
            const discoveredDirs = Array.dedupe([...(rootParsed?.project === undefined ? [] : [root]), ...matched.map(posix.dirname)]);
            const localRoots = new Set(Record.values(locals));
            const candidateRoots = Array.dedupe([...discoveredDirs, ...locked.members.map(Struct.get('root')), root]);
            const configPaths = Array.cartesianWith(Array.dedupe([...candidateRoots, ...localRoots].flatMap(NxWorkspace.ancestorsOrSelf)), [...CONFIGS], posix.join);
            const metaPaths = Array.cartesianWith(candidateRoots, ['project.json', 'package.json', '__init__.py', ...context.options.hostedManifests], posix.join);
            const hostedGlobs = Array.cartesianWith([...localRoots], context.options.hostedManifests, (at, m) => posix.join(escapeGlob(at), '**', escapeGlob(m)));
            const sources = [escapeGlob(lock), escapeGlob(posix.join(root, 'uv.toml')), ...[...configPaths, ...metaPaths].map(escapeGlob), ...hostedGlobs];
            const files = new Set((yield* context.glob(sources)).flat());
            const toParse = Array.dedupe([...discoveredDirs.map((d) => posix.join(d, MANIFEST)), ...[...files].filter((at) => CONFIGS.has(posix.basename(at)))]).filter((at) => at !== rootManifest);
            const tables = new Map<string, unknown>([...rootEntries, ...(yield* parseManyWith(fs, context.workspaceRoot, toParse, lock))]);
            const pyprojects = new Map(
                [...tables]
                    .filter(([at]) => posix.basename(at) === MANIFEST)
                    .flatMap(([at, raw]) =>
                        decodePyproject(raw).pipe(
                            Option.map((doc) => [at, doc] as const),
                            Option.toArray,
                        ),
                    ),
            );
            const gone = Array.difference(locked.members.map(Struct.get('root')), discoveredDirs);
            const stale = locked.stale ?? (gone.length > 0 ? `${gone.join(', ')} left the workspace, run uv lock` : undefined);
            const members = stale === undefined ? locked.members : discoveredDirs.map((at) => ({ id: at, name: UndefinedOr.map(pyprojects.get(posix.join(at, MANIFEST))?.project?.name, UvWorkspace.normalize) ?? dirName(at), root: at }));
            const projects = Array.dedupeWith([...members.map((member) => ({ ...member, named: true })), { name: dirName(root), id: stale === undefined ? locked.id : root, root, named: !files.has(posix.join(root, 'project.json')) && !files.has(posix.join(root, 'package.json')) }], (a, b) => a.root === b.root);
            const rootName = context.readProjectName(root, projects.find((project) => project.root === root)?.name);
            const rootEnvironments = UndefinedOr.map(context.options.environmentPath, (at) => context.resolveOutput(at, root, rootName));
            const manifests = Record.map(locals, (at, id) => {
                const doc = pyprojects.get(posix.join(at, MANIFEST));
                const hatch = doc?.tool?.hatch?.build;
                const hooked = [hatch, ...Record.values(hatch?.targets ?? {})].some((each) => each?.hooks !== undefined);
                const pureBackend = PURE_BACKENDS.test(doc?.['build-system']?.['build-backend'] ?? '');
                const stubsOnly = (doc?.project?.classifiers ?? []).includes('Typing :: Stubs Only');
                return {
                    project: doc?.project,
                    pure: !hooked && pureBackend,
                    compiles: locked.resolution[id]?.source?.virtual === undefined && (!pureBackend || (hooked && !stubsOnly)),
                    editables: (hatch?.['dev-mode-dirs'] ?? []).map((d) => context.relativize(resolve(context.workspaceRoot, at, d))).filter(NxWorkspace.isWorkspacePath),
                };
            });
            const targetsOf = (dir: string) => editableCache.getOrInsertComputed(dir, () => resolveEditableTargets(context.workspaceRoot, dir));
            const anyLocalCompiles = Record.values(manifests).some(Struct.get('compiles'));
            const allEditables = Array.dedupe(Record.values(manifests).flatMap(Struct.get('editables')));
            const editableLinks = Array.dedupe(allEditables.flatMap((dir) => targetsOf(dir).map(({ link }) => join(context.workspaceRoot, link))));
            const providers = Map.groupBy(
                Record.toEntries(locked.resolution).flatMap(([id, { name }]) => (name === undefined || id in locals ? [] : [{ id, name }])),
                Struct.get('name'),
            );
            const manifestOwners = new Set([...files].filter((at) => hostedFiles.has(posix.basename(at))).flatMap((at) => Array.fromNullishOr(NxWorkspace.ancestors(at).find((f) => localRoots.has(f)))));
            const hosts = new Set(Record.keys(Record.filter(locals, (at) => manifestOwners.has(at))));
            const shared = projects.filter((project) => project.root === root).flatMap(({ id }) => locked.groups(id));
            const workspaceGroups = projects.flatMap(({ id }) => locked.groups(id));
            const groupClosures = new Map<string, ReadonlySet<string>>();
            const memberRoots = new Set(members.map(Struct.get('root')));
            const parents = new Set(Array.dedupe([...memberRoots, root]).flatMap(NxWorkspace.ancestors));
            const publishIndex = flag('--index', index.find((r) => r['publish-url'] !== undefined)?.name);
            const rootRange = rootParsed?.project?.['requires-python'];
            const installations = yield* locked.installations(join(context.workspaceRoot, root), targets, UvWorkspace.python(rootRange));
            const interpreter = ['uv', 'python', 'find', '--project', root, '--system', ...Option.toArray(context.env('UV_PYTHON'))].map(quoteShellArg).join(' ');
            const interpreterInputs = [...['.python-version', '.python-versions', 'uv.toml'].map((f) => NxWorkspace.fileset(root, f)), { runtime: `${interpreter} --show-version` }];
            const frozenInputs = [NxWorkspace.fileset(lock), ...interpreterInputs];
            const lockedInputs = [...Array.dedupe([root, ...discoveredDirs, ...localRoots]).map((d) => NxWorkspace.fileset(d, MANIFEST)), ...RESOLUTION.map((name) => ({ env: name })), { runtime: 'uv --color never --project . self version --short' }, ...frozenInputs];
            const localNames = (ids: Iterable<string>, nameFor: (d: string, dist: string) => string = (_, dist) => dist) => Array.dedupe([...ids].flatMap((id) => Option.zipWith(Record.get(locals, id), Option.fromUndefinedOr(locked.resolution[id]?.name), nameFor).pipe(Option.toArray))).toSorted();

            const foreign = siblings.filter((other) => other.lock !== lock);
            const knownRoots = new Set([...foreign, ...projects].map(Struct.get('root')));
            const projectRoots = projects.map(Struct.get('root'));
            const generated = [...foreign.flatMap(Struct.get('generated')), ...projects.flatMap(({ root: at, name }) => generatedAt(at, name))];
            const separate = [...foreign.map(Struct.get('root')).filter((at) => !projectRoots.includes(at)), ...configRoots.filter((at) => at !== root), ...generated];
            const sharedFiles = Array.dedupe(context.options.typeCheckFiles?.[root] ?? []);
            const sourceGlobs = [posix.join(escapeGlob(root), '**', '*.py.lock'), ...sharedFiles.map(escapeGlob), ...outermostRoots([root, ...projectRoots]).map((at) => posix.join(escapeGlob(at), '**', '*.{py,pyi}'))];
            const [scriptLocks = [], ...sourceFiles] = yield* context.glob(sourceGlobs);
            const pythonFiles = Array.dedupe(sourceFiles.flat());
            const defined = projects.map((member) => {
                const excluded = outermostRoots(separate.filter((at) => at !== member.root && NxWorkspace.isContained(posix.relative(member.root, at))));
                const separated = new Set(excluded);
                const ownFiles = pythonFiles.filter((file) => NxWorkspace.isContained(posix.relative(member.root, file)));
                const pkg = locked.resolution[member.id];
                const own = locked.groups(member.id);
                const owner = member.root === root;
                const ancestors = NxWorkspace.ancestorsOrSelf(member.root);
                const entryIds = [member.id, ...(owner ? members.map(Struct.get('id')) : [])].flatMap((id) => locked.extras(id));
                const declaredClosure = locked.declared(entryIds);
                const settings = (tool: keyof typeof SETTINGS) =>
                    Array.findFirst(Array.cartesian(ancestors, Record.toEntries<string, readonly string[]>(SETTINGS[tool])), ([at, [file, keys]]) =>
                        Option.map(Option.fromUndefinedOr(keys.reduce<unknown>((h, k) => (Predicate.hasProperty(h, k) ? h[k] : undefined), tables.get(posix.join(at, file)))), (table) => ({ at, table })),
                    );
                const pytestSettings = settings('pytest').pipe(
                    Option.flatMap(({ table }) => decodePytest(table)),
                    Option.map(({ pytest, ini_options, ...stated }) => ({ ...pytest, ...ini_options, ...stated })),
                );
                const patterns = pytestSettings.pipe(Option.flatMapNullishOr(Struct.get('python_files')), Option.match({ onNone: () => ['test_*.py', '*_test.py'], onSome: (h) => (Predicate.isString(h) ? h.split(/\s+/v).filter(String.isNonEmpty) : h) }));
                const { classifiers = [], dynamic = [], scripts = {}, 'gui-scripts': guiScripts = {}, version, 'requires-python': range = rootRange } = manifests[member.id]?.project ?? {};
                const packaged = pkg?.source?.directory !== undefined || pkg?.source?.editable !== undefined;
                const versioned = packaged && version !== undefined && !dynamic.includes('version');
                const resolvePath = (tpl: string | undefined) => UndefinedOr.map(tpl, (at) => context.resolveOutput(at, member.root, member.name));
                const outputPath = resolvePath(context.options.outputPath);
                const environmentPath = resolvePath(context.options.environmentPath);
                const folder = outputPath ?? posix.join(root, 'dist');
                const distribution = `${member.name.replaceAll('-', '_')}-${pkg?.version ?? '*'}`;
                const exclusions = [folder, ...Array.fromNullishOr(environmentPath)].flatMap((at) => (NxWorkspace.ancestorsOrSelf(at).includes(member.root) ? [excluding(at)] : []));
                const projectFiles = ['{projectRoot}/**/*', ...exclusions];
                const python = flag('--python-version', UvWorkspace.python(range));
                const nxName = context.readProjectName(member.root, member.name);
                const cachePath = (tool: string, project = nxName) => posix.join(context.cacheRoot, tool, 'nx', NxWorkspace.slug(project));
                const leaves = memberRoots.has(member.root) && !parents.has(member.root) ? [member.root] : [];
                const others = owner ? projects.filter((o) => o.root !== member.root) : [];
                const otherRoots = new Set(others.map(Struct.get('root')));
                const namedInput = context.input(member.root);
                const environment = (tool: string, { matches = PYTHON, groupName, pooled = false, alone = false }: { readonly matches?: readonly string[]; readonly groupName?: string; readonly pooled?: boolean; readonly alone?: boolean } = {}) =>
                    Option.gen(function* () {
                        const toolPackages = new Set((yield* Option.fromUndefinedOr(providers.get(tool))).map(Struct.get('id')));
                        const included = !declaredClosure.isDisjointFrom(toolPackages);
                        const eligible = [...own, ...shared].filter((c) => (groupName === undefined ? c.name !== 'bench' : c.name === groupName));
                        const group = eligible.find(({ id }) => locked.dependencies(id).some((d) => toolPackages.has(d))) ?? (included && groupName === undefined ? undefined : eligible.find(({ id }) => !groupClosures.getOrInsertComputed(id, () => locked.declared([id])).isDisjointFrom(toolPackages)));
                        yield* (groupName === undefined && included) || group !== undefined ? Option.some(true) : Option.none();
                        const solitary = alone && group !== undefined;
                        const alike = group === undefined ? [] : workspaceGroups.filter(({ name }) => name === group.name).map(Struct.get('id'));
                        const spanning = !solitary && (owner || own.some((r) => r.name === group?.name && r.id !== group.id));
                        const everyone = !solitary && (spanning || (pooled && conflicts === undefined && group !== undefined && shared.includes(group)));
                        const rootScoped = everyone || (solitary && shared.includes(group));
                        const groups = spanning ? alike : Array.fromNullishOr(group?.id);
                        const selected = everyone ? [...projects.flatMap(({ id }) => locked.extras(id)), ...alike] : [...(solitary ? [] : entryIds), ...groups];
                        const installed = installations(selected);
                        const localCompiles = anyLocalCompiles && [...locked.reach(selected)].some((id) => manifests[id]?.compiles === true);
                        const compiled = localCompiles ? Array.dedupe([...installed.compiled, ...Array.match(platforms, { onEmpty: () => [...NxWorkspace.Platform.literals], onNonEmpty: Function.identity })]).toSorted() : installed.compiled;
                        const reachedLocals = solitary ? Array.empty<string>() : [...locked.reach([...entryIds, ...groups])];
                        const editables = Array.dedupe(reachedLocals.flatMap((id) => manifests[id]?.editables ?? [])).toSorted();
                        const resolvedTargets = editables.flatMap(targetsOf);
                        const dirInputs = Array.dedupe([...editables, ...resolvedTargets.filter((t) => t.isDir).map(Struct.get('rel'))])
                            .toSorted()
                            .flatMap((dir) => [NxWorkspace.fileset(dir, '**', '*'), `!${NxWorkspace.fileset(dir, '**', '*.md')}`]);
                        const fileInputs = Array.dedupe(resolvedTargets.filter((t) => !t.isDir).map(Struct.get('rel')))
                            .toSorted()
                            .map((f) => NxWorkspace.fileset(f));
                        const loads = Array.some<string>((k) => !k.endsWith('.plugins') || k === `${tool}.plugins`);
                        const pluginIds = groups
                            .flatMap((id) => locked.dependencies(id))
                            .filter((id) => {
                                const d = manifests[id]?.project;
                                return (matches.includes(STUBS) || !(d?.classifiers ?? []).includes('Typing :: Stubs Only')) && Array.match(Record.keys(d?.['entry-points'] ?? {}), { onEmpty: Function.constTrue, onNonEmpty: loads });
                            });
                        const localIds = reachedLocals.filter((id) => id in locals && locked.resolution[id]?.source?.virtual === undefined);
                        const envFolder = rootScoped ? rootEnvironments : environmentPath;
                        return {
                            options: {
                                project: root,
                                selection: solitary ? [...(shared.includes(group) ? [] : ['--package', member.name]), '--only-group', group.name] : [...(everyone ? ['--all-packages'] : ['--package', member.name]), '--all-extras', '--no-default-groups', ...flag('--group', group?.name)],
                                ...(envFolder !== undefined && { environment: posix.join(envFolder, hashArray([root, ...installed.names])) }),
                                ...(compiled.length > 0 && { compiled }),
                            },
                            kept: owner || !rootScoped,
                            sharedEnvironment: rootScoped,
                            compiled,
                            includes: (name: string) => installed.names.includes(name),
                            importInputs: [...dirInputs, ...fileInputs],
                            localIds,
                            pluginIds,
                        };
                    });
                const check = (
                    command: Array.NonEmptyReadonlyArray<string>,
                    {
                        executor = 'check',
                        technology = Array.headNonEmpty(command),
                        cwd = root,
                        weight = 1,
                        caches = Array.empty<string>(),
                        folders = leaves,
                        extraFiles = Array.empty<string>(),
                        place = (paths: readonly string[]): { readonly args: readonly string[]; readonly source?: string; readonly base?: string } => ({ args: paths }),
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
                        yield* Array.isReadonlyArrayNonEmpty(folders) ? Option.some(folders) : Option.none();
                        const { options, kept, sharedEnvironment, compiled, includes, importInputs, localIds, pluginIds } = yield* select(matches);
                        const matchers = matches.map((pattern) => Glob.make(pattern));
                        const ignored = ignore.map((pattern) => Glob.make(pattern));
                        const found = (scoped ? pythonFiles : ownFiles).some((file) => {
                            const name = posix.basename(file);
                            return (extraFiles.includes(file) || matchers.some((glob) => Glob.match(glob, name))) && !ignored.some((glob) => Glob.match(glob, name)) && (!scoped || separated.isDisjointFrom(new Set(NxWorkspace.ancestors(file))));
                        });
                        yield* found ? Option.some(found) : Option.none();
                        const dirs = scoped ? [cwd] : folders;
                        const configDirs = Array.dedupe([cwd, ...folders].flatMap(NxWorkspace.ancestorsOrSelf)).filter((at) => !otherRoots.has(at));
                        const baseInputs: NonNullable<TargetConfiguration['inputs']> = [
                            ...Array.cartesianWith(dirs, inputGlobs, (at, p) => NxWorkspace.fileset(at, '**', p)),
                            ...Array.cartesianWith(dirs, excludeGlobs, (at, p) => `!${NxWorkspace.fileset(at, '**', p)}`),
                            ...extraFiles.map((f) => NxWorkspace.fileset(f)),
                            ...exclusions,
                            ...(scoped ? outermostRoots([...otherRoots].filter((at) => NxWorkspace.isContained(posix.relative(member.root, at)))).map(excluding) : []),
                            ...Array.cartesianWith(configDirs, configs, NxWorkspace.fileset),
                            ...[...variables, ...(strict && !scoped && compiled.some((system) => system === process.platform) ? Environment.compiler : [])].map((name) => ({ env: name })),
                            ...(portable ? [] : [context.platformInput]),
                            ...(strict ? lockedInputs : frozenInputs),
                            ...(scoped && others.length > 0 ? [{ input: 'default', projects: Array.dedupe(others.map((o) => context.readProjectName(o.root, o.name))).toSorted() }] : []),
                            ...(resolves ? [...importInputs, ...(scoped ? [] : [`^${namedInput}`])] : []),
                        ];
                        const scopedArgs = scoped ? excluded.flatMap((at) => ['--exclude', `./${Glob.escape(posix.relative(member.root, at)).replaceAll(' ', globalThis.String.raw`\ `)}/`]) : [];
                        const { args, ...placed } = place([...folders, ...extraFiles].map((at) => NxWorkspace.relativize(cwd, at)));
                        const knownPlugins = resolves
                            ? localNames(
                                  pluginIds.filter((id) => Option.exists(Record.get(locals, id), (at) => knownRoots.has(at))),
                                  context.readProjectName,
                              ).filter((n) => n !== nxName)
                            : Array.empty<string>();
                        const unmanagedInputs = resolves
                            ? Array.dedupe(
                                  localIds.flatMap((id) =>
                                      Record.get(locals, id).pipe(
                                          Option.filter((at) => at !== member.root && !knownRoots.has(at)),
                                          Option.toArray,
                                      ),
                                  ),
                              )
                                  .toSorted()
                                  .flatMap((dir) => [NxWorkspace.fileset(dir, '**', '*'), `!${NxWorkspace.fileset(dir, '**', '*.md')}`])
                            : Array.empty<string>();
                        return {
                            scoped,
                            includes,
                            environment: options,
                            held: [...(kept ? Array.fromNullishOr(options.environment) : []), ...caches],
                            sharedEnvs: sharedEnvironment ? Array.fromNullishOr(options.environment) : [],
                            row: {
                                technology,
                                portable,
                                target: {
                                    executor: context.executor(executor),
                                    cache: true,
                                    ...(weight > 1 && { weight }),
                                    options: { ...options, ...(strict && { locked: true }), cwd, command: [...command, ...args, ...scopedArgs], ...placed, ...(!Record.isEmptyRecord(env) && { env }) },
                                    inputs: Array.dedupe([
                                        ...baseInputs,
                                        ...unmanagedInputs,
                                        ...(knownPlugins.length > 0
                                            ? [
                                                  { input: namedInput, projects: [...knownPlugins] },
                                                  { input: namedInput, projects: [...knownPlugins], dependencies: true },
                                              ]
                                            : []),
                                        ...excluded.map(excluding),
                                    ]),
                                    metadata: { help: Plugin.help(`uv run ${command.join(' ')} --help`) },
                                } satisfies TargetConfiguration,
                            },
                        };
                    });
                const hosted = context.options.hostedManifests.some((m) => files.has(posix.join(member.root, m))) || [...locked.reach([member.id])].some((id) => id !== member.id && hosts.has(id));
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
                const tyFolders = owner ? [root, ...outermostRoots(projects.map(Struct.get('root')).filter((at) => !NxWorkspace.isContained(posix.relative(root, at))))] : [];
                const startOf = (tool: keyof typeof SETTINGS) => Option.match(settings(tool), { onNone: () => (NxWorkspace.isContained(posix.relative(root, member.root)) ? root : member.root), onSome: Struct.get('at') });
                const mypyRoot = startOf('mypy');
                const mypySettings = settings('mypy').pipe(Option.flatMap(({ table }) => decodeMypy(table)));
                const mypyWorkers = workerOverride.pipe(
                    Option.orElse(() => Option.flatMapNullishOr(mypySettings, Struct.get('num_workers'))),
                    Option.match({ onNone: () => 1, onSome: (n) => (n === 'auto' ? Number.min(context.cores, MAX_AUTO_WORKERS) : Number.max(1, n)) }),
                );
                const silenced = mypySettings.pipe(
                    Option.flatMapNullishOr(Struct.get('disable_error_code')),
                    Option.exists((codes) => (Predicate.isString(codes) ? codes.split(/[\s,]+/v) : codes).some((code) => code === 'import' || code === 'import-not-found')),
                );
                const imported = Array.head((manifests[member.id]?.editables ?? []).flatMap((base) => targetsOf(base).flatMap(({ rel, link }) => (rel === member.root ? [{ base, link }] : []))));
                const placement = imported.pipe(
                    Option.map(({ base, link }): { readonly source: string; readonly base?: string } => ({ source: NxWorkspace.relativize(mypyRoot, link), base: NxWorkspace.relativize(mypyRoot, base) })),
                    Option.orElse(() => Option.liftPredicate({ source: NxWorkspace.relativize(mypyRoot, member.root) }, ({ source }) => !packaged && source.split('/').every((part) => IMPORTABLE.test(part)))),
                );
                const typed = {
                    cwd: Option.match(placement, { onNone: () => (files.has(posix.join(member.root, '__init__.py')) ? posix.dirname(member.root) : member.root), onSome: () => mypyRoot }),
                    configs: Struct.keys(SETTINGS.mypy),
                    variables: ['MYPYPATH'],
                    portable: Option.exists(mypySettings, ({ platform }) => platform !== undefined),
                    place: (paths: readonly string[]) => Option.match(placement, { onNone: () => ({ args: paths }), onSome: (placed) => ({ args: [], ...placed }) }),
                };
                const steps = Array.getSomes([
                    ...Array.match(platforms, { onEmpty: () => [{ technology: 'ty', targeted: Array.empty<string>() }], onNonEmpty: Array.map((platform) => ({ technology: `ty-${platform}`, targeted: ['--python-platform', platform] })) }).map(({ technology, targeted }) =>
                        check(['ty', 'check', ...targeted], {
                            technology,
                            weight: 5,
                            folders: tyFolders,
                            extraFiles: Array.dedupe(context.options.typeCheckFiles?.[root] ?? []),
                            configs: ['ty.toml', MANIFEST],
                            inputGlobs: [...TYPED_SOURCES, MANIFEST, '.ignore', '.gitignore'],
                            variables: ['PYTHONPATH', 'TY_CONFIG_FILE', 'TY_UV', 'UV'],
                            env: { UV_LOCKED: 'true' },
                            strict: true,
                            scoped: true,
                        }),
                    ),
                    check(['mypy', ...(Option.isSome(placement) ? ['--explicit-package-bases'] : []), ...python, '--cache-dir', NxWorkspace.relativize(typed.cwd, cachePath('mypy', rootName))], { ...typed, weight: mypyWorkers, select: (matches) => environment('mypy', { matches, pooled: silenced }) }),
                    check(
                        [
                            'refurb',
                            ...settings('refurb').pipe(
                                Option.toArray,
                                Array.flatMap(({ at }) => ['--config-file', NxWorkspace.relativize(typed.cwd, posix.join(at, MANIFEST))]),
                            ),
                            ...python,
                        ],
                        { ...typed, env: { MYPY_CACHE_DIR: devNull, [MYPY_WORKERS]: '0' } },
                    ),
                    check(['vulture'], { cwd: startOf('vulture'), matches: ['*.py'], inputGlobs: ['*.py'], configs: [MANIFEST], portable: true, resolves: false }),
                ]);
                const benchmark = { ...pytest, matches: ['bench_*.py'], select: (matches: readonly string[]) => environment('pytest-benchmark', { matches, groupName: 'bench' }) };
                const tasks = {
                    test: check(['pytest'], {
                        ...pytest,
                        place: (f) => ({ args: [...f, '-o', `cache_dir=${posix.join('$NX_WORKSPACE_ROOT', cachePath('pytest'))}`, ...f.flatMap((at) => Array.cartesianWith(['', '*'], benchmark.matches, (n, pattern) => `--ignore-glob=${posix.join(at.replaceAll(/[*?\[]/gv, '[$&]'), n, pattern)}`))] }),
                        matches: patterns,
                        ignore: benchmark.matches,
                        select: (matches) => Option.orElse(environment('pytest', { matches, groupName: 'test' }), () => environment('pytest', { matches })),
                    }),
                    bench: check(['pytest'], benchmark),
                };
                const suites = Array.getSomes(Record.values(tasks));
                const kept = member.root === shallowest ? [...Array.fromNullishOr(environmentPath), ...['mypy', 'pytest'].map((tool) => posix.join(context.cacheRoot, tool, 'nx'))] : [...(owner ? [cachePath('mypy')] : []), ...[...steps, ...suites].flatMap(Struct.get('held'))];
                const cachePatterns = [...leaves.map((l) => posix.join(Glob.escape(l), '**', '__pycache__')), ...(owner ? [Glob.escape(posix.join(member.root, '.venv'))] : []), ...Array.dedupe(kept).map((at) => Glob.escape(at))];
                const clean = { ...(packaged && outputPath !== undefined && { patterns: [Glob.escape(outputPath)] }), cachePatterns };
                const linked = Array.dedupe(
                    locked
                        .extras(member.id)
                        .flatMap((id) => locked.dependencies(id))
                        .flatMap((id) => Array.fromNullishOr(locals[id])),
                )
                    .filter((at) => at !== member.root && knownRoots.has(at))
                    .map(NxWorkspace.projectAt);
                const checkTargets = [
                    ...(owner
                        ? [
                              {
                                  technology: 'uv',
                                  portable: true,
                                  target: {
                                      executor: context.nxExecutor('run'),
                                      cache: true,
                                      options: { commands: [{ command: ['uv', 'lock', '--check', '--project', '.'], cwd: root, env: LOCKED_ENV }] },
                                      inputs: lockedInputs,
                                      metadata: { help: Plugin.help('uv lock --help', '--offline') },
                                  } satisfies TargetConfiguration,
                              },
                          ]
                        : []),
                    ...steps.map(Struct.get('row')),
                ].map((row) => ({ verb: 'check', merge: true, ...row }));
                const ownerChecks = owner ? steps.filter(Struct.get('scoped')).map(({ row: { technology } }) => context.targetName('check', technology)) : Array.empty<string>();
                const upgrade = owner
                    ? [
                          context.upgrade({
                              options: {
                                  cwd: member.root,
                                  commands: Array.map(
                                      Array.prepend(
                                          scriptLocks.filter((at) => separated.isDisjointFrom(new Set(NxWorkspace.ancestors(at)))).map((at) => ['--no-config', '--script', posix.relative(member.root, posix.format(Struct.pick(posix.parse(at), ['dir', 'name'])))]),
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
                const { pure = false, compiles = false } = manifests[member.id] ?? {};
                const build = packaged
                    ? [
                          {
                              verb: 'build',
                              portable: pure,
                              release: versioned,
                              target: {
                                  executor: 'nx:run-commands',
                                  cache: true,
                                  options: { command: ['uv', 'build', '--project', '.', '--package', member.name, '--no-sources', ...flag('--python', range), '--out-dir', posix.relative(root, folder)], cwd: root },
                                  inputs: [...projectFiles, ...(owner ? [] : [NxWorkspace.fileset(root, MANIFEST)]), ...(pure ? [] : [...interpreterInputs, context.platformInput, ...(compiles ? Environment.compiler.map((name) => ({ env: name })) : [])])],
                                  outputs: [`${distribution}.tar.gz`, `${distribution}-*.whl`, '.gitignore'].map((file) => NxWorkspace.fileset(folder, file)),
                                  metadata: { help: Plugin.help('uv build --help', '--wheel') },
                              } satisfies TargetConfiguration,
                          },
                      ]
                    : [];
                const source = posix.relative(root, member.root) || '.';
                const pins = posix.join(posix.relative(root, folder), 'requirements.txt');
                const reached = [...locked.reach([member.id])];
                const built = localNames(reached);
                const install =
                    packaged && !Record.isEmptyRecord({ ...scripts, ...guiScripts })
                        ? [
                              {
                                  verb: 'install',
                                  target: {
                                      executor: context.nxExecutor('run'),
                                      weight: reached.some((id) => manifests[id]?.compiles === true) ? context.cores : Number.clamp(built.length, { minimum: 1, maximum: context.cores }),
                                      options: {
                                          commands: [
                                              { command: ['uv', '--color', 'never', 'export', '--locked', '--project', '.', '--package', member.name, '--no-default-groups', '--no-emit-project', '--no-editable', '--no-hashes', '--quiet', '--output-file', pins], env: LOCKED_ENV, forwardAllArgs: false },
                                              ['uv', 'tool', 'install', '--with-requirements', pins, ...built.flatMap((name) => ['--reinstall-package', name]), ...flag('--python', range), source.includes('/') || source === '.' ? source : `./${source}`],
                                          ],
                                          cwd: root,
                                      },
                                      inputs: [...projectFiles, `^${namedInput}`, ...lockedInputs],
                                      metadata: { description: 'Installs the member scripts at the versions uv.lock pins', help: Plugin.help('uv tool install --help', '--editable') },
                                  } satisfies TargetConfiguration,
                              },
                          ]
                        : [];
                const publishing = (preview: readonly string[]) => Array.make('uv', '--project', root, 'publish', ...preview, ...publishIndex, '{args.file}');
                const publish =
                    versioned && !dynamic.includes('classifiers') && !classifiers.some((name) => name.startsWith('Private ::'))
                        ? [context.publish({ dependsOn: [context.targetName('build')], files: ['**/*.whl', '**/*.tar.gz'], options: { commands: [publishing([])], preview: [publishing(['--dry-run'])] }, help: 'uv publish --help' })]
                        : [];
                const hostedSuite = hosts.has(member.id);
                const test = Option.toArray(tasks.test).map(({ includes, row: { target } }) => {
                    const flags = [...(includes('hypothesis') ? ['--hypothesis-seed'] : []), ...(includes('pytest-randomly') ? ['--randomly-seed'] : [])];
                    return { verb: hostedSuite ? 'test-host' : 'test', ...(platforms.length > 0 && { platforms }), ...(flags.length > 0 && { sampling: { flags } }), target: { ...target, ...(hostedSuite && { cache: false, parallelism: false }) } };
                });
                const bench = Option.toArray(tasks.bench).map(({ environment: selected, row: { target } }) =>
                    Plugin.bench(context, {
                        inputs: target.inputs,
                        options: {
                            ...selected,
                            locked: true,
                            targets: leaves.map((at) => NxWorkspace.relativize(root, at)),
                            cacheDir: cachePath('pytest'),
                            ...(Option.exists(pytestSettings, ({ timeout }) => timeout !== undefined) && { timeoutPlugin: true }),
                            outputDir: resolvePath(context.options.benchmarkPath) ?? posix.join(root, '.benchmarks'),
                            suite: member.name,
                        },
                        help: 'uv run pytest --help',
                    }),
                );
                return {
                    root: member.root,
                    ownerChecks,
                    sharedEnvs: [...steps, ...suites].flatMap(Struct.get('sharedEnvs')),
                    checks: checkTargets.length > 0,
                    clean,
                    project: { ...(member.named && { name: member.name }), ...(versioned && { release: { version: { versionActionsOptions: { lock } } } }), ...(linked.length > 0 && { implicitDependencies: linked }), targets: [...checkTargets, ...upgrade, ...build, ...install, ...publish, ...test, ...bench] },
                };
            });
            const ownerDependencies = defined.flatMap(Struct.get('ownerChecks')).map((target) => ({ projects: [NxWorkspace.projectAt(root)], target }));
            const sharedPatterns = root === shallowest ? [] : Array.dedupe(defined.flatMap(Struct.get('sharedEnvs'))).map((at) => Glob.escape(at));
            return {
                sources,
                listings: [`**/${posix.basename(lock)}`, ...memberPatterns, ...sourceGlobs, ...allEditables.map((d) => posix.join(escapeGlob(d), '**'))],
                installed: editableLinks,
                environment: ['UV_PYTHON', MYPY_WORKERS],
                executables: ['uv'],
                warnings: Array.fromNullishOr(stale).map((reason) => `no checker, test, or build target from ${lock}: ${reason}`),
                projects: Record.fromIterableWith(defined, ({ root: at, checks, clean: { cachePatterns, ...clean }, project }) => {
                    const patterns = Array.dedupe([...cachePatterns, ...(at === root ? sharedPatterns : [])]);
                    const joined = at !== root && checks && ownerDependencies.length > 0 ? [{ name: context.targetName('check'), technology: null, target: { dependsOn: ['...', ...ownerDependencies] } satisfies TargetConfiguration }] : [];
                    const cleaned = { ...clean, ...(patterns.length > 0 && { cachePatterns: patterns }) };
                    return [at, { ...project, targets: [...project.targets, ...joined], ...(Struct.keys(cleaned).length > 0 && { clean: cleaned }) }] as const;
                }),
            };
        });
        return loadLock;
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
