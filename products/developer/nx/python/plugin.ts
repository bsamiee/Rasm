import { lstatSync, readdirSync, readlinkSync, statSync } from 'node:fs';
import { basename, dirname, join, posix, resolve } from 'node:path';
import { escapeGlob, hashArray, type TargetConfiguration } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { NxError } from '@rasm/nx/errors';
import { Plugin } from '@rasm/nx/plugin';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { inc, major, minor, minSatisfying, RANGE_PATTERN } from '@renovatebot/pep440';
import { Array, Effect, FileSystem, Function, Glob, identity, Option, Order, Predicate, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';
import { Ini, Toml } from 'effect/encoding';

// --- [VALUES] --------------------------------------------------------------------------

const MANIFEST = 'pyproject.toml';
const SEPARATORS = /[\-._]+/gv;
const PYTEST = { 'pytest.toml': [], '.pytest.toml': [], 'pytest.ini': [], '.pytest.ini': [], [MANIFEST]: ['tool', 'pytest'], 'tox.ini': ['pytest'], 'setup.cfg': ['tool:pytest'] } as const;
const CLAUSES = new RegExp(RANGE_PATTERN, 'giu');
const STUBS = '*.pyi';
const PYTHON: readonly string[] = ['*.py', STUBS];
const TYPED_SOURCES = [...PYTHON, 'py.typed'];
const MAX_AUTO_WORKERS = 8;
const MYPY_WORKERS = 'MYPY_NUM_WORKERS';
const DISCOVERY_ENV = ['UV_CONFIG_FILE', 'UV_NO_CONFIG', 'UV_PREVIEW_FEATURES', 'UV_PYTHON', 'UV_PYTHON_PREFERENCE'];
const RESOLUTION_ENV = [...DISCOVERY_ENV, 'UV_PYTHON_ARCH', 'UV_PYTHON_DOWNLOADS'];
const UV_ENV = [...RESOLUTION_ENV, 'CC', 'CXX', 'SDKROOT', 'MACOSX_DEPLOYMENT_TARGET', 'CMAKE_PREFIX_PATH', 'CPATH', 'HDF5_DIR', 'PKG_CONFIG_PATH', 'CFLAGS', 'CPPFLAGS', 'CXXFLAGS', 'LDFLAGS'];
const CACHED_TOOLS = ['mypy', 'refurb', 'pytest'];

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LOCKFILE]

const strings = Schema.Array(Schema.String);
const emptyStrings = strings.pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));
const LockSource = Schema.Struct(Struct.Record(['editable', 'virtual', 'directory', 'path', 'registry', 'git', 'url'] as const, Schema.optionalKey(Schema.String)));
const LockDep = Schema.Struct({ name: Schema.String, version: Schema.optionalKey(Schema.String), source: Schema.optionalKey(LockSource), extra: Schema.optionalKey(strings) });
const LockDepRecord = Schema.Record(Schema.String, Schema.Array(LockDep)).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})));
const LockPackage = Schema.Struct({ name: Schema.String, version: Schema.optionalKey(Schema.String), source: Schema.optionalKey(LockSource), dependencies: Schema.Array(LockDep).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))), 'dev-dependencies': LockDepRecord, 'optional-dependencies': LockDepRecord });
const Lockfile = Schema.Struct({ version: Schema.Literal(1), manifest: Schema.Struct({ members: emptyStrings }).pipe(Schema.optionalKey), package: Schema.Array(LockPackage).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) });
const decodeLockfile = Schema.decodeUnknownEffect(Lockfile);

// --- [PYPROJECT]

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
    'dev-dependencies': Schema.optionalKey(Schema.Unknown),
    environments: Schema.optionalKey(strings),
    index: Schema.Struct({ name: Schema.optionalKey(Schema.String), 'publish-url': Schema.optionalKey(Schema.String) }).pipe(Schema.Array, Schema.optionalKey),
});
const HatchTool = Schema.Struct({ build: Schema.Struct({ 'dev-mode-dirs': Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey) }).pipe(Schema.optionalKey) });
const MypyWorkers = Schema.Union([Schema.Literal('auto'), Schema.Int, Schema.FiniteFromString.check(Schema.isInt())]);
const decodeMypyWorkers = Schema.decodeUnknownOption(MypyWorkers);
const Pyproject = Schema.Struct({
    project: Schema.optionalKey(ProjectTable),
    'dependency-groups': Schema.optionalKey(Schema.Unknown),
    tool: Schema.Struct({
        uv: Schema.optionalKey(UvTool),
        hatch: Schema.optionalKey(HatchTool),
        mypy: Schema.optionalKey(Schema.Struct({ num_workers: Schema.optionalKey(MypyWorkers) })),
        pytest: Schema.optionalKey(PytestSettings),
        refurb: Schema.optionalKey(Schema.Unknown),
        vulture: Schema.optionalKey(Schema.Unknown),
    }).pipe(Schema.optionalKey),
});

const decodePyproject = Schema.decodeUnknownOption(Pyproject);
const decodePytest = Schema.decodeUnknownOption(PytestSettings);
const decodePlatform = Schema.decodeUnknownOption(Schema.TemplateLiteralParser(["sys_platform == '", Schema.NonEmptyString, "'"]));

// --- [OPTIONS]

const Options = Schema.Struct({
    ...Struct.Record(['outputPath', 'environmentPath', 'benchmarkPath'], Schema.optionalKey(Schema.NonEmptyString)),
    benchmarkAssets: Schema.Record(Schema.NonEmptyString, Schema.Record(Schema.NonEmptyString, Schema.NonEmptyString)).pipe(Schema.optionalKey),
    hostedManifests: Schema.Array(Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    typeCheckFiles: Schema.Record(Schema.NonEmptyString, Schema.Array(Schema.NonEmptyString)).pipe(Schema.optionalKey),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const localPathOf = (source: typeof LockSource.Type | undefined) => source?.editable ?? source?.virtual ?? source?.directory ?? source?.path;
const flag = (name: string, value: string | undefined): readonly string[] => (value === undefined ? [] : [name, value]);
const excluding = (at: string) => `!${NxWorkspace.fileset(at, '**', '*')}`;
const toolCaches = (cacheRoot: string, tool: string) => posix.join(cacheRoot, tool, 'nx');
const toolCache = (cacheRoot: string, tool: string, project: string) => posix.join(toolCaches(cacheRoot, tool), NxWorkspace.slug(project));
const outermostRoots = (roots: readonly string[]) => {
    const distinct = new Set(roots);
    return [...distinct].filter((at) => distinct.isDisjointFrom(new Set(NxWorkspace.ancestors(at))));
};
const resolveEditableTargets = (workspaceRoot: string, dir: string) => {
    const at = join(workspaceRoot, dir);
    const stat = lstatSync(at, { throwIfNoEntry: false });
    const descendants =
        stat?.isDirectory() === true
            ? readdirSync(at, { recursive: true, withFileTypes: true })
                  .filter((entry) => entry.isSymbolicLink())
                  .map(({ parentPath, name }) => join(parentPath, name))
            : [];
    return [...descendants, ...(stat?.isSymbolicLink() === true ? [at] : [])].flatMap((link) => {
        const target = resolve(dirname(link), readlinkSync(link));
        const rel = NxWorkspace.relativize(workspaceRoot, target);
        return NxWorkspace.isWorkspacePath(rel) ? [{ rel, isDir: statSync(target, { throwIfNoEntry: false })?.isDirectory() === true }] : [];
    });
};
const lockedMembersOf = (lockfile: typeof Lockfile.Type, workspaceRoot: string, root: string) => {
    const names = new Set(lockfile.manifest?.members);
    return lockfile.package.flatMap((pkg, index) => {
        const loc = localPathOf(pkg.source);
        return loc !== undefined && (names.size > 0 ? names.has(pkg.name) : NxWorkspace.normalizeRoot(loc) === '.') ? [{ id: `p:${index}`, name: pkg.name, root: NxWorkspace.relativize(workspaceRoot, resolve(workspaceRoot, root, loc)), pkg }] : [];
    });
};
const parseLockWith = (fs: FileSystem.FileSystem, workspaceRoot: string, lock: string) =>
    fs.readFileString(join(workspaceRoot, lock)).pipe(
        Effect.flatMap((t) => Effect.fromResult(Toml.parse(t))),
        Effect.flatMap(decodeLockfile),
        Effect.mapError((cause) => NxError.of({ _tag: 'Undecodable', files: [lock] }, lock, cause)),
    );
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
    nodes: Effect.fnUntraced(function* (missed, context) {
        const fs = yield* FileSystem.FileSystem;
        const configRoots = context.configFiles.map(posix.dirname);
        const [shallowest = '.'] = Array.sortWith(configRoots, (at) => NxWorkspace.ancestors(at).length, Order.Number);
        const toolchain = hashArray(UV_ENV.map((name) => Option.getOrElse(context.env(name), () => '')));
        const workerOverride = context.env(MYPY_WORKERS).pipe(Option.flatMap(decodeMypyWorkers));
        const missedSet = new Set(missed);
        const hostedFiles = new Set(context.options.hostedManifests);
        const editableCache = new Map<string, ReturnType<typeof resolveEditableTargets>>();
        const dirName = (dir: string) => basename(join(context.workspaceRoot, dir));

        const siblingEntries = yield* Effect.forEach(
            context.configFiles.filter((l) => !missedSet.has(l)),
            (lock) => {
                const root = posix.dirname(lock);
                return parseLockWith(fs, context.workspaceRoot, lock).pipe(
                    Effect.map((lf) =>
                        Array.dedupeWith([...lockedMembersOf(lf, context.workspaceRoot, root), { name: dirName(root), root }], (a, b) => a.root === b.root).map(({ name, root: dir }) => ({
                            lock,
                            root: dir,
                            name: context.readProjectName(dir, name),
                            generated: [context.options.environmentPath, context.options.outputPath].flatMap((tpl) => (tpl === undefined ? [] : [context.resolveOutput(tpl, dir, name)])),
                        })),
                    ),
                    Effect.orElseSucceed(() => [{ lock, root, name: context.readProjectName(root, dirName(root)), generated: Array.empty<string>() }]),
                );
            },
            { concurrency: 'unbounded' },
        );

        const loadLock = Effect.fnUntraced(function* (lock: string) {
            const root = posix.dirname(lock);
            const rootManifest = posix.join(root, MANIFEST);
            const [lockfile, rootEntries] = yield* Effect.all([parseLockWith(fs, context.workspaceRoot, lock), parseManyWith(fs, context.workspaceRoot, [rootManifest], lock)], { concurrency: 'unbounded' });
            const rootParsed = Option.getOrUndefined(decodePyproject(rootEntries[0]?.[1]));
            const { members: memberGlobs = [], exclude = [] } = rootParsed?.tool?.uv?.workspace ?? {};
            const platforms = Array.dedupe((rootParsed?.tool?.uv?.environments ?? []).flatMap((marker) => marker.split(' and ').flatMap((clause) => Option.toArray(decodePlatform(clause.trim())).map(([, platform]) => platform))));
            const memberPatterns = memberGlobs.map((p) => posix.normalize(posix.join(root, p, MANIFEST)));
            const memberExcludes = exclude.flatMap((p) => {
                const norm = posix.normalize(posix.join(root, p));
                return [norm, posix.join(norm, '**')];
            });
            const matched = memberPatterns.length === 0 ? [] : (yield* context.glob(memberPatterns, memberExcludes)).flat().filter(NxWorkspace.isWorkspacePath);
            const hasRoot = rootParsed?.project !== undefined || rootParsed?.['dependency-groups'] !== undefined || rootParsed?.tool?.uv?.['dev-dependencies'] !== undefined;
            const discoveredDirs = Array.dedupe([...(hasRoot ? [root] : []), ...matched.map(posix.dirname)]);
            const lockedMembers = lockedMembersOf(lockfile, context.workspaceRoot, root);
            const allLocalRoots = Array.dedupe(lockfile.package.flatMap((pkg) => Array.fromNullishOr(localPathOf(pkg.source)).map((loc) => context.relativize(resolve(context.workspaceRoot, root, loc)))));
            const candidateRoots = Array.dedupe([...discoveredDirs, ...lockedMembers.map(Struct.get('root')), root]);
            const pytestPaths = Array.cartesianWith(Array.dedupe([...candidateRoots, ...allLocalRoots].flatMap(NxWorkspace.ancestorsOrSelf)), Record.keys(PYTEST), posix.join);
            const metaPaths = Array.cartesianWith(candidateRoots, ['project.json', 'package.json', '__init__.py', ...context.options.hostedManifests], posix.join);
            const hostedGlobs = Array.cartesianWith(allLocalRoots, context.options.hostedManifests, (at, m) => posix.join(escapeGlob(at), '**', escapeGlob(m)));
            const sources = [escapeGlob(lock), escapeGlob(posix.join(root, 'uv.toml')), ...[...pytestPaths, ...metaPaths].map(escapeGlob), ...hostedGlobs];
            const files = new Set((yield* context.glob(sources)).flat());
            const toParse = Array.dedupe([...discoveredDirs.map((d) => posix.join(d, MANIFEST)), ...[...files].filter((at) => posix.basename(at) in PYTEST)]).filter((at) => at !== rootManifest);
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
            const discoveredNames = new Map(discoveredDirs.map((d) => [d, Option.fromUndefinedOr(UndefinedOr.map(pyprojects.get(posix.join(d, MANIFEST))?.project?.name, (name) => name.toLowerCase().replaceAll(SEPARATORS, '-')))] as const));
            const lockedByRoot = new Map(lockedMembers.map((m) => [m.root, m.name] as const));
            const stalePart = (label: string, dirs: readonly string[]) => (dirs.length === 0 ? [] : [`${label}: ${dirs.join(', ')}`]);
            const staleReason = [
                ...stalePart(
                    'unlocked members',
                    discoveredDirs.filter((d) => !lockedByRoot.has(d)),
                ),
                ...stalePart('missing members', lockedMembers.filter((m) => !discoveredNames.has(m.root)).map(Struct.get('root'))),
                ...stalePart(
                    'renamed members',
                    discoveredDirs.filter((d) => lockedByRoot.has(d) && Option.exists(discoveredNames.get(d) ?? Option.none(), (n) => lockedByRoot.get(d) !== n)),
                ),
            ].join('; ');
            const stale = String.isNonEmpty(staleReason);
            const packages = stale ? Array.empty<typeof LockPackage.Type>() : lockfile.package;
            const locals: Record.ReadonlyRecord<string, string> = Record.fromEntries(packages.flatMap((pkg, i) => Array.fromNullishOr(localPathOf(pkg.source)).map((loc) => [`p:${i}`, context.relativize(resolve(context.workspaceRoot, root, loc))] as const)));
            const members = stale ? discoveredDirs.map((d) => ({ id: d, name: Option.getOrElse(discoveredNames.get(d) ?? Option.none(), () => dirName(d)), root: d, named: true })) : lockedMembers.map(({ id, name, root: d }) => ({ id, name, root: d, named: true }));
            const projects = Array.dedupeWith([...members, { name: dirName(root), id: root, root, named: !files.has(posix.join(root, 'project.json')) && !files.has(posix.join(root, 'package.json')) }], (a, b) => a.root === b.root);
            const manifests = Record.map(locals, (at) => {
                const doc = pyprojects.get(posix.join(at, MANIFEST));
                return { project: doc?.project, editables: (doc?.tool?.hatch?.build?.['dev-mode-dirs'] ?? []).map((d) => context.relativize(resolve(context.workspaceRoot, at, d))).filter(NxWorkspace.isWorkspacePath) };
            });
            const allEditables = Array.dedupe(Record.values(manifests).flatMap(Struct.get('editables')));
            const byId = new Map<string, typeof LockPackage.Type>(packages.map((pkg, i) => [`p:${i}`, pkg] as const));
            const byName = Map.groupBy(
                packages.map((pkg, i) => ({ pkg, i })),
                ({ pkg }) => pkg.name,
            );
            const sourceKeys = Struct.keys(LockSource.fields);
            const resolveDep = (dep: typeof LockDep.Type): readonly string[] =>
                (byName.get(dep.name) ?? [])
                    .filter(({ pkg }) => (dep.version === undefined || pkg.version === dep.version) && (dep.source === undefined || (pkg.source !== undefined && sourceKeys.every((k) => dep.source?.[k] === undefined || pkg.source?.[k] === dep.source[k]))))
                    .flatMap(({ pkg, i }) => [`p:${i}`, ...(dep.extra ?? []).filter((e) => e in pkg['optional-dependencies']).map((e) => `p:${i}#e:${e}`)]);
            const adj = new Map<string, readonly string[]>(
                packages.flatMap((pkg, i) => [
                    [`p:${i}`, Array.dedupe(pkg.dependencies.flatMap(resolveDep))] as const,
                    ...Record.toEntries(pkg['optional-dependencies']).map(([e, deps]) => [`p:${i}#e:${e}`, Array.dedupe([`p:${i}`, ...deps.flatMap(resolveDep)])] as const),
                    ...Record.toEntries(pkg['dev-dependencies']).map(([g, deps]) => [`p:${i}#g:${g}`, Array.dedupe(deps.flatMap(resolveDep))] as const),
                ]),
            );
            const graphNodes = [...adj.keys()];
            const edges = [...adj.entries()].flatMap(([s, ts]) => ts.map((t) => [s, t] as const));
            const ownedNodes = new Set([...Record.keys(locals), ...graphNodes.filter((id) => id.includes('#'))]);
            const close =
                (g: { readonly reach: (s: Iterable<string>) => readonly string[] }) =>
                (starts: readonly string[]): ReadonlySet<string> =>
                    new Set(Array.match(g.reach(starts), { onEmpty: () => starts, onNonEmpty: identity }));
            const dependencies = (id: string) => adj.get(id) ?? [];
            const reach = close(Reach(graphNodes, edges));
            const reachDeclared = close(
                Reach(
                    graphNodes,
                    edges.filter(([s]) => ownedNodes.has(s)),
                ),
            );
            const extras = (id: string) => [id, ...Record.keys(byId.get(id)?.['optional-dependencies'] ?? {}).map((e) => `${id}#e:${e}`)];
            const groupsOf = (id: string) => Record.keys(byId.get(id)?.['dev-dependencies'] ?? {}).map((name) => ({ name, id: `${id}#g:${name}` }));
            const externalRows = packages.flatMap((pkg, i) => (`p:${i}` in locals ? [] : [{ id: `p:${i}`, name: pkg.name }]));
            const providers = new Map([...Map.groupBy(externalRows, Struct.get('name'))].map(([n, rows]) => [n, new Set(rows.map(Struct.get('id')))]));
            const localRoots = new Set(Record.values(locals));
            const manifestOwners = new Set([...files].filter((at) => hostedFiles.has(posix.basename(at))).flatMap((at) => Array.fromNullishOr(NxWorkspace.ancestors(at).find((f) => localRoots.has(f)))));
            const hosts = new Set(Record.keys(Record.filter(locals, (at) => manifestOwners.has(at))));
            const rootMember = members.find((m) => m.root === root);
            const shared = rootMember === undefined ? [] : groupsOf(rootMember.id);
            const workspaceGroups = members.flatMap(({ id }) => groupsOf(id));
            const groupClosures = new Map<string, ReadonlySet<string>>();
            const memberRoots = new Set(members.map(Struct.get('root')));
            const parents = new Set(Array.dedupe([...memberRoots, root]).flatMap(NxWorkspace.ancestors));
            const publishIndex = flag('--index', (rootParsed?.tool?.uv?.index ?? []).find((r) => r['publish-url'] !== undefined)?.name);
            const rootRange = rootParsed?.project?.['requires-python'];
            const interpreter = ['uv', 'python', 'find', '--project', root, ...(Option.contains(context.env('UV_PYTHON_PREFERENCE'), 'only-system') ? ['--system'] : []), ...Option.toArray(context.env('UV_PYTHON'))].map(quoteShellArg).join(' ');
            const interpreterInputs = [
                ...['.python-version', '.python-versions', 'uv.toml'].map((f) => NxWorkspace.fileset(root, f)),
                NxWorkspace.fileset(lock),
                { runtime: `uv --color never --project . self version --short && ${interpreter} --show-version` },
                context.platformInput,
                ...RESOLUTION_ENV.map((name) => ({ env: name })),
            ];
            const workspaceManifestInputs = [...Array.dedupe([root, ...discoveredDirs, ...localRoots]).map((d) => NxWorkspace.fileset(d, MANIFEST)), ...interpreterInputs];
            const localNames = (ids: Iterable<string>, nameFor: (d: string, dist: string) => string = (_, dist) => dist) => Array.dedupe([...ids].flatMap((id) => Option.zipWith(Record.get(locals, id), Option.fromUndefinedOr(byId.get(id)?.name), nameFor).pipe(Option.toArray))).toSorted();

            return {
                sources,
                listings: [`**/${posix.basename(lock)}`, ...memberPatterns, ...allEditables.map((d) => posix.join(escapeGlob(d), '**'))],
                environment: [MYPY_WORKERS, ...(context.options.environmentPath === undefined ? DISCOVERY_ENV : UV_ENV)],
                warnings: stale ? [`no checker, test, or build target from ${lock}, uv lock rewrites it: ${staleReason}`] : [],
                members: projects.map((member) => {
                    const pkg = byId.get(member.id);
                    const own = groupsOf(member.id);
                    const owner = member.root === root;
                    const ancestors = NxWorkspace.ancestorsOrSelf(member.root);
                    const entryIds = [member.id, ...(owner ? members.map(Struct.get('id')) : [])].flatMap(extras);
                    const declaredClosure = reachDeclared(entryIds);
                    const pytestFound = Array.findFirst(Array.cartesian(ancestors, Record.toEntries(PYTEST)), ([at, [file, keys]]) => decodePytest(keys.reduce<unknown>((h, k) => (Predicate.hasProperty(h, k) ? h[k] : undefined), tables.get(posix.join(at, file)))));
                    const pytestSettings = Option.map(pytestFound, ({ pytest, ini_options, ...settings }) => ({ ...pytest, ...ini_options, ...settings }));
                    const patterns = pytestSettings.pipe(Option.flatMapNullishOr(Struct.get('python_files')), Option.match({ onNone: () => ['test_*.py', '*_test.py'], onSome: (h) => (Predicate.isString(h) ? h.split(/\s+/v).filter(String.isNonEmpty) : h) }));
                    const { classifiers = [], dynamic = [], scripts = {}, 'gui-scripts': guiScripts = {}, version, 'requires-python': range = rootRange } = manifests[member.id]?.project ?? {};
                    const packaged = pkg?.source?.directory !== undefined || pkg?.source?.editable !== undefined;
                    const versioned = packaged && version !== undefined && !dynamic.includes('version');
                    const resolvePath = (tpl: string | undefined) => UndefinedOr.map(tpl, (at) => context.resolveOutput(at, member.root, member.name));
                    const outputPath = resolvePath(context.options.outputPath);
                    const environmentPath = resolvePath(context.options.environmentPath);
                    const base = files.has(posix.join(member.root, '__init__.py')) ? posix.dirname(member.root) : member.root;
                    const folder = outputPath ?? posix.join(root, 'dist');
                    const distribution = `${member.name.replaceAll('-', '_')}-${pkg?.version ?? '*'}`;
                    const exclusions = [folder, ...Array.fromNullishOr(environmentPath)].flatMap((at) => (NxWorkspace.ancestorsOrSelf(at).includes(member.root) ? [excluding(at)] : []));
                    const projectFiles = ['{projectRoot}/**/*', ...exclusions];
                    const python = Array.fromNullishOr(range).flatMap((spec) => {
                        const bounds = [...spec.matchAll(CLAUSES)].flatMap(({ groups }) => Array.fromNullishOr(groups?.['version'])).flatMap((b) => [b, ...Array.fromNullishOr(inc(b, 'patch')), ...Array.fromNullishOr(inc(b, 'minor'))]);
                        return Array.fromNullishOr(minSatisfying(bounds, spec)).flatMap((lowest) => ['--python-version', `${major(lowest)}.${minor(lowest)}`]);
                    });
                    const nxName = context.readProjectName(member.root, member.name);
                    const cachePath = (tool: string) => toolCache(context.cacheRoot, tool, nxName);
                    const configFor = (tool: 'refurb' | 'vulture') =>
                        UndefinedOr.map(
                            ancestors.map((at) => posix.join(at, MANIFEST)).find((f) => pyprojects.get(f)?.tool?.[tool] !== undefined),
                            (f) => posix.relative(base, f),
                        );
                    const leaves = memberRoots.has(member.root) && !parents.has(member.root) ? [member.root] : [];
                    const others = owner ? projects.filter((o) => o.root !== member.root) : [];
                    const otherRoots = new Set(others.map(Struct.get('root')));
                    const namedInput = context.input(member.root);
                    const environment = (tool: string, matches: readonly string[], groupName?: string) =>
                        Option.gen(function* () {
                            const toolPackages = yield* Option.fromUndefinedOr(providers.get(tool));
                            const included = !declaredClosure.isDisjointFrom(toolPackages);
                            const eligible = [...own, ...shared].filter((c) => (groupName === undefined ? c.name !== 'bench' : c.name === groupName));
                            const group = eligible.find(({ id }) => dependencies(id).some((d) => toolPackages.has(d))) ?? (included && groupName === undefined ? undefined : eligible.find(({ id }) => !groupClosures.getOrInsertComputed(id, () => reachDeclared([id])).isDisjointFrom(toolPackages)));
                            yield* (groupName === undefined && included) || group !== undefined ? Option.some(true) : Option.none();
                            const shadowed = own.some((r) => r.name === group?.name && r.id !== group.id);
                            const allPackages = owner || shadowed;
                            const selection = allPackages ? ['--all-packages'] : ['--package', member.name];
                            const groups = group === undefined ? [] : (allPackages ? workspaceGroups : [group]).filter(({ name }) => name === group.name).map(Struct.get('id'));
                            const editables = Array.dedupe([...reach([...(shadowed ? members.map(Struct.get('id')).flatMap(extras) : entryIds), ...groups])].flatMap((id) => manifests[id]?.editables ?? [])).toSorted();
                            const resolvedTargets = editables.flatMap((dir) => editableCache.getOrInsertComputed(dir, () => resolveEditableTargets(context.workspaceRoot, dir)));
                            const dirInputs = Array.dedupe([...editables, ...resolvedTargets.filter((t) => t.isDir).map(Struct.get('rel'))])
                                .toSorted()
                                .flatMap((dir) => [NxWorkspace.fileset(dir, '**', '*'), `!${NxWorkspace.fileset(dir, '**', '*.md')}`]);
                            const fileInputs = Array.dedupe(resolvedTargets.filter((t) => !t.isDir).map(Struct.get('rel')))
                                .toSorted()
                                .map((f) => NxWorkspace.fileset(f));
                            const loads = Array.some<string>((k) => !k.endsWith('.plugins') || k === `${tool}.plugins`);
                            const plugins = groups.flatMap(dependencies).filter((id) => {
                                const d = manifests[id]?.project;
                                return (matches.includes(STUBS) || !(d?.classifiers ?? []).includes('Typing :: Stubs Only')) && Array.match(Record.keys(d?.['entry-points'] ?? {}), { onEmpty: Function.constTrue, onNonEmpty: loads });
                            });
                            return {
                                group: group?.name,
                                selection,
                                includes: (name: string) => Option.exists(Option.fromUndefinedOr(providers.get(name)), (ids) => !declaredClosure.isDisjointFrom(ids) || groups.some((id) => !groupClosures.getOrInsertComputed(id, () => reachDeclared([id])).isDisjointFrom(ids))),
                                importInputs: [...dirInputs, ...fileInputs],
                                plugins: localNames(plugins, context.readProjectName).filter((n) => n !== nxName),
                            };
                        });
                    const mypyWorkers = workerOverride.pipe(
                        Option.orElse(() => Array.findFirst(ancestors, (at) => Option.fromUndefinedOr(pyprojects.get(posix.join(at, MANIFEST))?.tool?.mypy?.num_workers))),
                        Option.match({ onNone: () => 1, onSome: (n) => (n === 'auto' ? Math.min(context.cores, MAX_AUTO_WORKERS) : Math.max(1, n)) }),
                    );
                    const check = (
                        command: Array.NonEmptyReadonlyArray<string>,
                        {
                            cwd = base,
                            weight = 1,
                            folders = leaves,
                            extraFiles = Array.empty<string>(),
                            list = identity<readonly string[]>,
                            matches = PYTHON,
                            ignore = Array.empty<string>(),
                            inputGlobs = TYPED_SOURCES,
                            excludeGlobs = Array.empty<string>(),
                            configs = ['mypy.ini', '.mypy.ini', MANIFEST, 'setup.cfg'],
                            variables = ['MYPYPATH'],
                            assignments = Record.empty<string, string>(),
                            resolves = true,
                            locked = false,
                            scoped = false,
                            select = (g: readonly string[]) => environment(Array.headNonEmpty(command), g),
                        } = {},
                    ) =>
                        Option.gen(function* () {
                            yield* Array.isReadonlyArrayNonEmpty(folders) ? Option.some(folders) : Option.none();
                            const { group, selection, includes, importInputs, plugins } = yield* select(matches);
                            const venv = UndefinedOr.map(environmentPath, (at) => posix.relative(root, posix.join(at, toolchain, hashArray([root, ...selection]), group ?? '.venv')));
                            const entryEnv = { ...assignments, ...(scoped && { UV_LOCKED: 'true' }), ...UndefinedOr.match(venv, { onUndefined: () => ({ VIRTUAL_ENV: '' }), onDefined: (at) => ({ UV_PROJECT_ENVIRONMENT: at }) }) };
                            const uv = (verb: 'run' | 'sync', extra: readonly string[], project: string) => ['uv', verb, ...extra, locked ? '--locked' : '--frozen', '--no-active', '--project', project, ...selection, '--all-extras', '--no-default-groups', ...flag('--group', group)];
                            const relProject = NxWorkspace.relativize(cwd, root);
                            const prefix = uv('run', [venv === undefined ? '--isolated' : '--exact'], relProject);
                            const noSyncPrefix = uv('run', ['--no-sync'], relProject);
                            const sync = UndefinedOr.map(venv, (at) => ({ key: posix.join(root, at), entry: { command: uv('sync', [], '.'), cwd: root, env: { UV_PROJECT_ENVIRONMENT: at } } }));
                            const globs = [...extraFiles.map(escapeGlob), ...Array.cartesianWith(folders, matches, (at, f) => posix.join(escapeGlob(at), '**', f))];
                            const ignored = Array.cartesianWith(folders, ignore, (at, f) => posix.join(escapeGlob(at), '**', f));
                            const dirs = scoped ? [cwd] : folders;
                            const configDirs = Array.dedupe([cwd, ...folders].flatMap(NxWorkspace.ancestorsOrSelf)).filter((at) => !otherRoots.has(at));
                            const baseInputs: NonNullable<TargetConfiguration['inputs']> = [
                                ...Array.cartesianWith(dirs, inputGlobs, (at, p) => NxWorkspace.fileset(at, '**', p)),
                                ...Array.cartesianWith(dirs, excludeGlobs, (at, p) => `!${NxWorkspace.fileset(at, '**', p)}`),
                                ...extraFiles.map((f) => NxWorkspace.fileset(f)),
                                ...importInputs,
                                ...exclusions,
                                ...(scoped ? outermostRoots([...otherRoots].filter((at) => NxWorkspace.isContained(posix.relative(member.root, at)))).map(excluding) : []),
                                ...Array.cartesianWith(configDirs, configs, NxWorkspace.fileset),
                                ...variables.map((env) => ({ env })),
                                ...(locked ? workspaceManifestInputs : interpreterInputs),
                                ...(scoped && others.length > 0 ? [{ input: 'default', projects: Array.dedupe(others.map((o) => context.readProjectName(o.root, o.name))).toSorted() }] : []),
                                ...(resolves ? [`^${namedInput}`] : []),
                                ...(resolves && plugins.length > 0
                                    ? [
                                          { input: namedInput, projects: [...plugins] },
                                          { input: namedInput, projects: [...plugins], dependencies: true },
                                      ]
                                    : []),
                            ];
                            return {
                                globs: [...globs, ...ignored],
                                plan: (hits: ReadonlyMap<string, readonly string[]>, excluded: readonly string[]) => {
                                    const skipped = new Set(ignored.flatMap((p) => hits.get(p) ?? []));
                                    const outside = new Set(excluded);
                                    const scopedArgs = scoped ? excluded.flatMap((at) => ['--exclude', `./${Glob.escape(posix.relative(member.root, at)).replaceAll(' ', globalThis.String.raw`\ `)}/`]) : [];
                                    const args = [...command, ...list([...folders, ...extraFiles].map((at) => NxWorkspace.relativize(cwd, at))), ...scopedArgs];
                                    const matchedAny = globs.flatMap((p) => hits.get(p) ?? []).some((f) => !skipped.has(f) && (!scoped || outside.isDisjointFrom(new Set(NxWorkspace.ancestors(f)))));
                                    return matchedAny
                                        ? Option.some({
                                              prefix,
                                              weight,
                                              sync,
                                              includes,
                                              entry: { command: [...prefix, ...args], cwd, env: entryEnv },
                                              noSyncEntry: { command: [...noSyncPrefix, ...args], cwd, env: entryEnv },
                                              inputs: [...baseInputs, ...excluded.map(excluding)],
                                              help: Plugin.help(`uv run ${command.join(' ')} --help`),
                                          })
                                        : Option.none();
                                },
                            };
                        });
                    const hosted = context.options.hostedManifests.some((m) => files.has(posix.join(member.root, m))) || [...reach([member.id])].some((id) => id !== member.id && hosts.has(id));
                    const pytest = { cwd: root, locked: true, folders: hosted ? [] : leaves, inputGlobs: ['*'], excludeGlobs: ['*.md'], configs: [...Record.keys(PYTEST), 'conftest.py'], variables: ['FONTCONFIG_FILE', 'PYTEST_ADDOPTS', 'PYTEST_PLUGINS', 'PYTEST_DISABLE_PLUGIN_AUTOLOAD'] };
                    const tyFolders = owner ? [root, ...outermostRoots(projects.map(Struct.get('root')).filter((at) => !NxWorkspace.isContained(posix.relative(root, at))))] : [];
                    const steps = Array.getSomes([
                        ...Array.match(platforms, { onEmpty: () => [Array.empty<string>()], onNonEmpty: Array.map((platform) => ['--python-platform', platform]) }).map((targeted) =>
                            check(['ty', 'check', ...targeted], {
                                cwd: root,
                                weight: context.cores,
                                folders: tyFolders,
                                extraFiles: Array.dedupe(context.options.typeCheckFiles?.[root] ?? []),
                                configs: ['ty.toml', MANIFEST],
                                inputGlobs: [...TYPED_SOURCES, MANIFEST, '.ignore', '.gitignore'],
                                variables: ['PYTHONPATH', 'TY_CONFIG_FILE', 'TY_UV', 'UV'],
                                locked: true,
                                scoped: true,
                            }),
                        ),
                        check(['mypy'], { weight: mypyWorkers, list: (f) => [...f, ...python, '--cache-dir', posix.relative(base, cachePath('mypy'))] }),
                        check(['refurb'], { weight: mypyWorkers, list: (f) => [...flag('--config-file', configFor('refurb')), ...python, ...f], assignments: { MYPY_CACHE_DIR: posix.relative(base, cachePath('refurb')) } }),
                        check(['vulture'], { list: (f) => [...flag('--config', configFor('vulture')), ...f], matches: ['*.py'], inputGlobs: ['*.py'], configs: [MANIFEST], variables: [], resolves: false }),
                    ]);
                    const benchmark = { ...pytest, matches: ['bench_*.py'], select: (matches: readonly string[]) => environment('pytest-benchmark', matches, 'bench') };
                    const tasks = {
                        test: check(['pytest'], {
                            ...pytest,
                            list: (f) => [...f, '-o', `cache_dir=${posix.join('$NX_WORKSPACE_ROOT', cachePath('pytest'))}`, ...f.flatMap((at) => Array.cartesianWith(['', '*'], benchmark.matches, (n, pattern) => `--ignore-glob=${posix.join(at.replaceAll(/[*?\[]/gv, '[$&]'), n, pattern)}`))],
                            matches: patterns,
                            ignore: benchmark.matches,
                            select: (g) => Option.orElse(environment('pytest', g, 'test'), () => environment('pytest', g)),
                        }),
                        bench: check(['pytest'], benchmark),
                    };
                    const scriptLocks = posix.join(escapeGlob(root), '**', '*.py.lock');
                    return {
                        lock,
                        root: member.root,
                        name: nxName,
                        generated: [...Array.fromNullishOr(environmentPath), ...Array.fromNullishOr(outputPath)],
                        globs: [...[...steps, ...Array.getSomes(Record.values(tasks))].flatMap(Struct.get('globs')), ...(owner ? [scriptLocks] : [])],
                        define: (everyone: readonly { readonly lock: string; readonly root: string; readonly name: string; readonly generated: readonly string[] }[], hits: ReadonlyMap<string, readonly string[]>) => {
                            const foreignRoots = everyone.flatMap((o) => (o.lock !== lock && !projects.some((s) => s.root === o.root) ? [o.root] : []));
                            const excluded = outermostRoots([...foreignRoots, ...configRoots.filter((at) => at !== root), ...everyone.flatMap(Struct.get('generated'))].filter((at) => at !== member.root && NxWorkspace.isContained(posix.relative(member.root, at))));
                            const checked = Array.filterMap(steps, (s) => Result.fromOption(s.plan(hits, excluded), Function.constVoid));
                            const planned = Record.map(
                                tasks,
                                Option.flatMap((s) => s.plan(hits, excluded)),
                            );
                            const sharedSyncs = Record.filter(
                                Array.groupBy(
                                    checked.flatMap((s) => Array.fromNullishOr(s.sync)),
                                    Struct.get('key'),
                                ),
                                (rows) => rows.length > 1,
                            );
                            const synced = new Set(Record.keys(sharedSyncs));
                            const checkerCommands = checked.map((s) => (s.sync !== undefined && synced.has(s.sync.key) ? s.noSyncEntry : s.entry));
                            const weight = Math.min(
                                context.cores,
                                checked.reduce((total, step) => total + step.weight, owner && synced.size === 0 ? 1 : 0),
                            );
                            const checkCommands = [
                                ...(owner ? [{ command: ['uv', 'lock', '--check', '--project', '.'], cwd: member.root }] : []),
                                ...(synced.size > 0
                                    ? [{ executor: context.nxExecutor('run'), options: { commands: [...Record.values(sharedSyncs).map((rows) => Array.headNonEmpty(rows).entry), { executor: context.nxExecutor('run'), options: { commands: checkerCommands, parallel: true, keepGoing: true } }] } }]
                                    : checkerCommands),
                            ];
                            const suites = Array.getSomes(Record.values(planned));
                            const cachePatterns = [
                                ...leaves.map((l) => posix.join(Glob.escape(l), '**', '__pycache__')),
                                ...(owner ? [Glob.escape(posix.join(member.root, '.venv'))] : []),
                                ...(checked.length > 0 ? ['mypy', 'refurb'].map((t) => Glob.escape(cachePath(t))) : []),
                                ...(suites.length > 0 ? [Glob.escape(cachePath('pytest'))] : []),
                                ...Array.dedupe([...checked, ...suites].flatMap(({ sync }) => Array.fromNullishOr(sync?.key))).map((p) => Glob.escape(p)),
                            ];
                            const sweep =
                                member.root === shallowest
                                    ? Array.dedupe([
                                          ...Array.fromNullishOr(environmentPath).flatMap((at) => [posix.join(Glob.escape(at), '*'), `!${Glob.escape(posix.join(at, toolchain))}`]),
                                          ...CACHED_TOOLS.flatMap((tool) => [posix.join(Glob.escape(toolCaches(context.cacheRoot, tool)), '*'), ...everyone.map(({ name }) => `!${Glob.escape(toolCache(context.cacheRoot, tool, name))}`)]),
                                      ])
                                    : [];
                            const clean = { ...(owner && { commands: [Array.make('uv', '--project', '.', 'cache', 'prune')], cwd: member.root }), ...(sweep.length > 0 && { patterns: sweep }), ...(cachePatterns.length > 0 && { cachePatterns }) };
                            const linked = Array.dedupe(
                                extras(member.id)
                                    .flatMap(dependencies)
                                    .flatMap((id) => Array.fromNullishOr(locals[id])),
                            )
                                .filter((at) => at !== member.root && everyone.some((o) => o.root === at))
                                .map(NxWorkspace.projectAt);
                            const buildCmd = ['uv', 'build', '--project', '.', '--package', member.name, '--no-sources', ...Array.fromNullishOr(range).flatMap((spec) => ['--python', spec]), ...Array.fromNullishOr(outputPath).flatMap((at) => ['--out-dir', posix.relative(root, at), '--clear', '--no-create-gitignore'])];
                            const buildOutputs = outputPath === undefined ? [`${distribution}.tar.gz`, `${distribution}-*.whl`, '.gitignore'].map((f) => NxWorkspace.fileset(folder, f)) : [NxWorkspace.fileset(outputPath)];
                            const checkInputs = Array.dedupe([...(owner ? workspaceManifestInputs : []), ...checked.flatMap(Struct.get('inputs'))]);
                            const checkHelp = Array.head(checked).pipe(
                                Option.map(Struct.get('help')),
                                Option.getOrElse(() => Plugin.help('uv lock --help', '--offline')),
                            );
                            const checkTarget =
                                checkCommands.length === 0
                                    ? undefined
                                    : { verb: 'check', merge: true, target: { executor: context.nxExecutor('run'), weight, cache: true, options: { commands: checkCommands, parallel: synced.size === 0 }, inputs: checkInputs, metadata: { help: checkHelp } } satisfies TargetConfiguration };
                            const outside = new Set(excluded);
                            const upgradeTarget = owner
                                ? context.upgrade({
                                      options: {
                                          cwd: member.root,
                                          commands: Array.map(
                                              Array.prepend(
                                                  (hits.get(scriptLocks) ?? []).filter((at) => outside.isDisjointFrom(new Set(NxWorkspace.ancestors(at)))).map((at) => ['--script', posix.relative(member.root, posix.format(Struct.pick(posix.parse(at), ['dir', 'name'])))]),
                                                  ['--project', '.'],
                                              ),
                                              (locked) => ({ apply: Array.make('uv', 'lock', '--upgrade', ...locked), preview: Array.make('uv', 'lock', '--upgrade', ...locked, '--dry-run') }),
                                          ),
                                      },
                                      inputs: workspaceManifestInputs,
                                      help: 'uv lock --help',
                                  })
                                : undefined;
                            const buildTarget = packaged
                                ? {
                                      verb: 'build',
                                      release: versioned,
                                      target: {
                                          executor: 'nx:run-commands',
                                          cache: true,
                                          options: { command: buildCmd, cwd: root },
                                          inputs: [...projectFiles, NxWorkspace.fileset(root, MANIFEST), ...interpreterInputs],
                                          outputs: buildOutputs,
                                          metadata: { help: Plugin.help('uv build --help', '--wheel') },
                                      } satisfies TargetConfiguration,
                                  }
                                : undefined;
                            const hasScripts = packaged && (!Record.isEmptyRecord(scripts) || !Record.isEmptyRecord(guiScripts));
                            const installMeta = { description: 'Installs the member scripts at the versions uv.lock pins', help: Plugin.help('uv tool install --help', '--editable') };
                            const relTarget = posix.relative(root, member.root) || '.';
                            const installCmd = `${['uv', '--color', 'never', 'export', '--locked', '--package', member.name, '--no-default-groups', '--no-emit-project', '--no-editable', '--no-hashes', '--quiet'].map(quoteShellArg).join(' ')} | ${[
                                'uv',
                                'tool',
                                'install',
                                '--with-requirements',
                                '-',
                                ...localNames(reach([member.id]))
                                    .filter((n) => n !== member.name)
                                    .flatMap((name) => ['--reinstall-package', name]),
                                ...flag('--python', range),
                                relTarget.includes('/') || relTarget === '.' ? relTarget : `./${relTarget}`,
                            ]
                                .map(quoteShellArg)
                                .join(' ')}`;
                            const installTarget = hasScripts ? { verb: 'install', target: { executor: 'nx:run-commands', weight: context.cores, options: { command: installCmd, cwd: root }, inputs: [...projectFiles, ...interpreterInputs], metadata: installMeta } satisfies TargetConfiguration } : undefined;
                            const publishable = versioned && !dynamic.includes('classifiers') && !classifiers.some((c: string) => c.startsWith('Private ::'));
                            const publishOpts = { commands: Array.make(Array.make('uv', '--project', root, 'publish', ...publishIndex, '{args.file}')), preview: [Array.make('uv', '--project', root, 'publish', '--dry-run', ...publishIndex, '{args.file}')], credentials: ['ACTIONS_ID_TOKEN_REQUEST_URL'] };
                            const publishTarget = publishable ? context.publish({ dependsOn: [context.targetName('build')], files: ['**/*.whl', '**/*.tar.gz'], options: publishOpts, help: 'uv publish --help' }) : undefined;
                            const testTarget = planned.test.pipe(
                                Option.map((t) => {
                                    const flags = [...(t.includes('hypothesis') ? ['--hypothesis-seed'] : []), ...(t.includes('pytest-randomly') ? ['--randomly-seed'] : [])];
                                    return { verb: 'test', ...(flags.length > 0 && { sampling: { flags } }), target: { executor: context.nxExecutor('run'), cache: true, options: { commands: [t.entry] }, inputs: Array.dedupe(t.inputs), metadata: { help: t.help } } satisfies TargetConfiguration };
                                }),
                                Option.getOrUndefined,
                            );
                            const benchOut = resolvePath(context.options.benchmarkPath) ?? posix.join(root, '.benchmarks');
                            const assets = context.options.benchmarkAssets?.[member.root];
                            const benchTimeout = Option.exists(pytestSettings, (s) => s.timeout !== undefined) ? { timeoutPlugin: true } : {};
                            const benchTarget = planned.bench.pipe(
                                Option.map((t) =>
                                    Plugin.bench(context, {
                                        inputs: [...Array.dedupe(t.inputs), ...Record.keys(assets ?? {}).map((at) => ({ fileset: NxWorkspace.fileset(at), includeIgnored: true }))],
                                        options: { cwd: t.entry.cwd, uvArgs: t.prefix, targets: leaves.map((at) => NxWorkspace.relativize(t.entry.cwd, at)), cacheDir: cachePath('pytest'), ...benchTimeout, env: t.entry.env, outputDir: benchOut, suite: member.name, ...(assets !== undefined && { assets }) },
                                        help: 'uv run pytest --help',
                                    }),
                                ),
                                Option.getOrUndefined,
                            );
                            return {
                                ...(member.named && { name: member.name }),
                                ...(versioned && { release: { version: { versionActionsOptions: { lock } } } }),
                                ...(linked.length > 0 && { implicitDependencies: linked }),
                                ...(Struct.keys(clean).length > 0 && { clean }),
                                targets: [checkTarget, upgradeTarget, buildTarget, installTarget, publishTarget, testTarget, benchTarget].filter(Predicate.isNotUndefined),
                            };
                        },
                    };
                }),
            };
        }, Effect.result);

        const loaded = yield* Effect.forEach(missed, loadLock, { concurrency: 'unbounded' });
        const planned = Array.getSuccesses(loaded).flatMap(Struct.get('members'));
        const everyone = [...siblingEntries.flat(), ...planned];
        const globs = Array.dedupe(planned.flatMap(Struct.get('globs')));
        const hits = new Map(Iterator.zip([globs, globs.length === 0 ? [] : yield* context.glob(globs)]));
        const byLock = new Map(Array.zip(missed, loaded));
        return (lock: string) =>
            UndefinedOr.map(byLock.get(lock), (result) =>
                result.pipe(
                    Result.map(({ members, listings, ...stamp }) => ({ ...stamp, projects: Record.fromIterableWith(members, ({ root, define }) => [root, define(everyone, hits)]), listings: [...listings, ...members.flatMap(Struct.get('globs'))] })),
                    Effect.fromResult,
                ),
            );
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
