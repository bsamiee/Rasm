import { existsSync, readdirSync } from 'node:fs';
import { join, posix, resolve } from 'node:path';
import process from 'node:process';
import { DependencyType, escapeGlob, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { getNamedInputs } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cache, Effect, Function, Glob, Match, Option, Predicate, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';
import { Toml } from 'effect/encoding';
import { CargoConfig } from '#/cargo-config';
import type { runCargo } from '#/executors/cargo/executor';
import type { resolveUnits } from '#/executors/resolve/executor';

// --- [VALUES] --------------------------------------------------------------------------

const COMPILER_FLAGS = ['--locked', '--keep-going', '--message-format', 'json-diagnostic-rendered-ansi'] as const;
const FEATURES = ['--all-features'] as const;
const SOURCES = ['default', '^default'];
const CONFIGS = { toolchain: ['rust-toolchain.toml', 'rust-toolchain'], clippy: ['.clippy.toml', 'clippy.toml'], nextest: ['.config/nextest.toml'], mutants: ['.cargo/mutants.toml'], insta: ['.config/insta.yaml', 'insta.yaml', '.insta.yaml'], dylint: ['dylint.toml'] };
const ARTIFACTS: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, readonly [prefix: string, suffix: string]>> = {
    win32: { bin: ['', '.exe'], cdylib: ['', '.dll'], dylib: ['', '.dll'], staticlib: ['', '.lib'] },
    darwin: { bin: ['', ''], cdylib: ['lib', '.dylib'], dylib: ['lib', '.dylib'], staticlib: ['lib', '.a'] },
    wasm: { bin: ['', '.wasm'], cdylib: ['', '.wasm'], staticlib: ['lib', '.a'] },
    linux: { bin: ['', ''], cdylib: ['lib', '.so'], dylib: ['lib', '.so'], staticlib: ['lib', '.a'] },
};
const TARGET_KINDS = [
    ['bin', 'autobins', 'src/bin', true, true],
    ['example', 'autoexamples', 'examples', false, false],
    ['test', 'autotests', 'tests', true, false],
    ['bench', 'autobenches', 'benches', false, false],
] as const;
const BUILTIN_PARENTS: Record.ReadonlyRecord<string, string> = { test: 'dev', bench: 'release' };
const README_NAMES = ['README.md', 'README.txt', 'README'] as const;
const DEP_TABLES = { dependencies: null, 'dev-dependencies': 'dev', dev_dependencies: 'dev', 'build-dependencies': 'build', build_dependencies: 'build' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const OptStr = Schema.optionalKey(Schema.String);
const OptBool = Schema.optionalKey(Schema.Boolean);
const OptStrings = Schema.Array(Schema.String).pipe(Schema.optionalKey);
const WsFlag = Schema.Struct({ workspace: Schema.Literal(true) });
const Dependencies = Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Struct({ ...Struct.Record(['package', 'version', 'path', 'git'], OptStr), workspace: OptBool })]));
const DepTable = Schema.optionalKey(Dependencies);
const DepGroups = Schema.Struct(Record.map(DEP_TABLES, () => DepTable));
const TargetEntry = Schema.Struct({ ...Struct.Record(['name', 'path'], OptStr), ...Struct.Record(['test', 'doctest', 'proc-macro', 'proc_macro'], OptBool), ...Struct.Record(['crate-type', 'crate_type'], OptStrings) });
const Publish = Schema.Union([Schema.Boolean, Schema.Array(Schema.String)]);
const Readme = Schema.Union([Schema.Boolean, Schema.String]);
const ShearField = { 'cargo-shear': Schema.optionalKey(Schema.Unknown) };
const CargoManifest = Schema.Struct({
    ...DepGroups.fields,
    ...Struct.Record(['bin', 'example', 'test', 'bench'], Schema.Array(TargetEntry).pipe(Schema.optionalKey)),
    lib: Schema.optionalKey(TargetEntry),
    target: Schema.optionalKey(Schema.Record(Schema.String, DepGroups)),
    patch: Schema.optionalKey(Schema.Record(Schema.String, Dependencies)),
    profile: Schema.optionalKey(Schema.Record(Schema.String, Schema.Struct(Struct.Record(['inherits', 'panic'], OptStr)))),
    package: Schema.optionalKey(
        Schema.Struct({
            name: Schema.NonEmptyString,
            ...Struct.Record(['version', 'edition'], Schema.optionalKey(Schema.Union([Schema.String, WsFlag]))),
            ...Struct.Record(['autobins', 'autoexamples', 'autotests', 'autobenches'], OptBool),
            publish: Schema.optionalKey(Schema.Union([Publish, WsFlag])),
            readme: Schema.optionalKey(Schema.Union([Readme, WsFlag])),
            build: Schema.optionalKey(Readme),
            workspace: OptStr,
            metadata: Schema.optionalKey(
                Schema.Struct({
                    ...ShearField,
                    nx: Schema.optionalKey(
                        Schema.Struct({
                            ...Struct.Record(['implicitDependencies', 'platforms', 'tags'], OptStrings),
                            host: Schema.optionalKey(Schema.NonEmptyString),
                            targets: Schema.optionalKey(
                                Schema.Record(
                                    Schema.String,
                                    Schema.declare((row: unknown): row is TargetConfiguration => Predicate.isObject(row)),
                                ),
                            ),
                        }),
                    ),
                }),
            ),
        }),
    ),
    workspace: Schema.optionalKey(
        Schema.Struct({
            members: OptStrings,
            exclude: OptStrings,
            dependencies: DepTable,
            package: Schema.optionalKey(Schema.Struct({ ...Struct.Record(['version', 'edition'], OptStr), publish: Schema.optionalKey(Publish), readme: Schema.optionalKey(Readme) })),
            metadata: Schema.optionalKey(Schema.Struct({ ...ShearField, dylint: Schema.optionalKey(Schema.Struct({ libraries: Schema.Array(Schema.Union([Schema.Struct({ path: Schema.String }), Schema.Struct({ git: Schema.String, pattern: Schema.String })])) })) })),
        }),
    ),
});
const Mutants = Schema.Struct({ output: OptStr });

type TargetKind = (typeof resolveUnits)['TargetKind']['Type'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const isForeignProject = (entry: string) => !/^[\p{XID_Start}_][\p{XID_Continue}\-]*$/v.test(entry) && !/^!|[\(\)*:\[\{\|\}]/v.test(entry);
const globMatchers = (patterns: readonly string[] = []) => patterns.map((pattern) => Glob.make(pattern.replace(/(?<!\/)\/+$/v, '')));
const isExcluded = (rel: string, excludes: readonly Glob.Glob[]) => excludes.some((glob) => Glob.match(glob, rel) || NxWorkspace.ancestors(rel).some((anc) => anc !== '.' && Glob.match(glob, anc)));

const extractDependencies = (manifest: typeof CargoManifest.Type, root: string, cwd: string, wsDeps: NonNullable<NonNullable<(typeof CargoManifest.Type)['workspace']>['dependencies']> = {}) =>
    [manifest, ...Record.values(manifest.target ?? {})].flatMap((group) =>
        Record.toEntries(DEP_TABLES).flatMap(([table, kind]) =>
            Record.toEntries(group[table] ?? {}).map(([key, spec]) => {
                const inherited = Predicate.isObject(spec) && spec.workspace === true;
                const base = inherited ? wsDeps[key] : spec;
                const baseObj = Predicate.isObject(base) ? base : undefined;
                const specObj = Predicate.isObject(spec) ? spec : undefined;
                const path = UndefinedOr.map(baseObj?.path, (at) => NxWorkspace.normalizeRoot(posix.join(inherited ? cwd : root, at)));
                const normalizable = kind === 'dev' || (baseObj?.path === undefined && baseObj?.git === undefined) || Predicate.isString(base) || baseObj.version !== undefined;
                return { name: baseObj?.package ?? specObj?.package ?? key, path, normalizable };
            }),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/Cargo.toml',
    options: Schema.Struct({ benchOutputPath: Schema.optionalKey(Schema.NonEmptyString) }),
    technology: 'rust',
    versionActions: true,
    dependencies: true,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { workspaceRoot, configFiles, options, executor, nxExecutor, isProject, relativize, glob } = context;
        const { bench } = yield* Effect.promise(() => import('#/executors/bench/executor'));
        const decodeHarness = Schema.decodeUnknownOption(bench.Harness);
        const normalizedAll = configFiles.map(NxWorkspace.normalizeRoot);
        const manifestsByRoot = new Map(normalizedAll.map((file) => [NxWorkspace.normalizeRoot(posix.dirname(file)), file] as const));
        const manifestCache = yield* Cache.make({ capacity: normalizedAll.length + 16, lookup: (file: string) => NxWorkspace.decodeFile(CargoManifest, file, { root: workspaceRoot, parse: Toml.parse }) });

        const ancestral = (file: string) => NxWorkspace.ancestors(NxWorkspace.normalizeRoot(posix.dirname(file))).map((at) => escapeGlob(posix.join(at, posix.basename(file))));

        const evaluateWorkspace = Effect.fnUntraced(function* (manifest: string) {
            const cwd = NxWorkspace.normalizeRoot(posix.dirname(manifest));
            const manifestName = posix.basename(manifest);
            const directory = resolve(workspaceRoot, cwd);
            const [rootManifest, config] = yield* Effect.all([Cache.get(manifestCache, manifest), CargoConfig.load(workspaceRoot, cwd, (at) => NxWorkspace.read(resolve(workspaceRoot, at)), context.env)], { concurrency: 'unbounded' });
            const { workspace, profile = {} } = rootManifest;
            const excludes = globMatchers(workspace?.exclude);
            const memberGlobs = globMatchers(workspace?.members);
            const directFiles = UndefinedOr.match(workspace, {
                onUndefined: () => (rootManifest.package === undefined ? Array.empty<string>() : [manifest]),
                onDefined: () =>
                    normalizedAll.filter((at) => {
                        const rel = NxWorkspace.normalizeRoot(posix.relative(cwd, posix.dirname(at)));
                        return NxWorkspace.isContained(rel) && (at === manifest ? rootManifest.package !== undefined : !isExcluded(rel, excludes) && memberGlobs.some((matcher) => Glob.match(matcher, rel)));
                    }),
            });

            const collectMembers = Effect.fnUntraced(function* (frontier: readonly string[], seen: ReadonlyMap<string, typeof CargoManifest.Type>): Effect.fn.Return<ReadonlyMap<string, typeof CargoManifest.Type>, Error> {
                const decoded = yield* Effect.forEach(frontier, (at) => Cache.get(manifestCache, at).pipe(Effect.map((m) => [at, m] as const)), { concurrency: 'unbounded' });
                const nextSeen = new Map([...seen, ...decoded]);
                const implicit =
                    workspace === undefined
                        ? Array.empty<string>()
                        : Array.dedupe(
                              decoded.flatMap(([at, m]) =>
                                  extractDependencies(m, NxWorkspace.normalizeRoot(posix.dirname(at)), cwd, workspace.dependencies).flatMap(({ path }) => {
                                      const depManifest = UndefinedOr.map(path, (p) => manifestsByRoot.get(p));
                                      const rel = UndefinedOr.map(path, (p) => NxWorkspace.normalizeRoot(posix.relative(cwd, p)));
                                      return depManifest !== undefined && rel !== undefined && !nextSeen.has(depManifest) && NxWorkspace.isContained(rel) && !isExcluded(rel, excludes) ? [depManifest] : [];
                                  }),
                              ),
                          );
                const valid = yield* Effect.filter(implicit, (at) => Cache.get(manifestCache, at).pipe(Effect.map((m) => m.workspace === undefined)), { concurrency: 'unbounded' });
                return Array.isReadonlyArrayNonEmpty(valid) ? yield* collectMembers(valid, nextSeen) : nextSeen;
            });

            const crates = [...(yield* collectMembers(directFiles, new Map())).entries()].flatMap(([manifestPath, own]) =>
                UndefinedOr.match(own.package, {
                    onUndefined: () => [],
                    onDefined: (pkg) => {
                        const root = NxWorkspace.normalizeRoot(posix.dirname(manifestPath));
                        const absRoot = join(workspaceRoot, root);
                        const has = (rel: string) => existsSync(join(absRoot, rel));
                        const version = Predicate.isObject(pkg.version) ? (workspace?.package?.version ?? '0.0.0') : (pkg.version ?? '0.0.0');
                        const edition = Predicate.isObject(pkg.edition) ? (workspace?.package?.edition ?? '2015') : (pkg.edition ?? '2015');
                        const rawPublish = Predicate.isObject(pkg.publish) ? workspace?.package?.publish : pkg.publish;
                        const publish: readonly string[] | null = Match.value(rawPublish).pipe(
                            Match.when(false, Array.empty<string>),
                            Match.when(true, Function.constNull),
                            Match.when(undefined, () => (pkg.version === undefined ? Array.empty<string>() : null)),
                            Match.orElse((registries) => registries),
                        );
                        const versioned = version !== '0.0.0' || publish === null;
                        const dependencies = extractDependencies(own, root, cwd, workspace?.dependencies);
                        const libTypes: readonly string[] = own.lib?.['proc-macro'] === true || own.lib?.proc_macro === true ? ['proc-macro'] : (own.lib?.['crate-type'] ?? own.lib?.crate_type ?? ['lib']);
                        const libDoctest = own.lib?.doctest ?? libTypes.some((t) => t === 'lib' || t === 'rlib' || t === 'dylib' || t === 'proc-macro');
                        const libRow = { kind: 'lib' as const, crateTypes: libTypes, name: (own.lib?.name ?? pkg.name).replaceAll('-', '_'), srcPath: posix.join(root, NxWorkspace.normalizeRoot(own.lib?.path ?? 'src/lib.rs')), test: own.lib?.test ?? true, doctest: libDoctest, uplifted: true };
                        const scanned = TARGET_KINDS.flatMap(([key, auto, dir, defaultTest, uplifted]) => {
                            const declared = own[key] ?? [];
                            const makeRow = (name: string, rel: string, test: boolean, crateTypes: readonly string[] = ['bin']) => ({ kind: key, crateTypes, name, srcPath: posix.join(root, rel), rel, test, doctest: false, uplifted });
                            const explicit = declared.map((entry) => {
                                const targetNameOf = entry.name ?? pkg.name;
                                const rel = NxWorkspace.normalizeRoot(entry.path ?? [...(key === 'bin' && targetNameOf === pkg.name ? ['src/main.rs'] : []), posix.join(dir, `${targetNameOf}.rs`)].find(has) ?? posix.join(dir, targetNameOf, 'main.rs'));
                                return makeRow(targetNameOf, rel, entry.test ?? defaultTest, entry['crate-type'] ?? entry.crate_type);
                            });
                            const seen = new Set(explicit.map(Struct.get('rel')));
                            const enabled = pkg[auto] ?? (edition !== '2015' || declared.length === 0);
                            const folderAbs = join(absRoot, dir);
                            const discovered =
                                enabled && existsSync(folderAbs)
                                    ? readdirSync(folderAbs, { withFileTypes: true }).flatMap((entry) =>
                                          Match.value(entry).pipe(
                                              Match.when(
                                                  (e) => e.isFile() && e.name.endsWith('.rs'),
                                                  (e) => [{ name: e.name.slice(0, -3), rel: posix.join(dir, e.name) }],
                                              ),
                                              Match.when(
                                                  (e) => e.isDirectory() && has(posix.join(dir, e.name, 'main.rs')),
                                                  (e) => [{ name: e.name, rel: posix.join(dir, e.name, 'main.rs') }],
                                              ),
                                              Match.orElse(Array.empty<{ readonly name: string; readonly rel: string }>),
                                          ),
                                      )
                                    : [];
                            return [...explicit, ...(enabled && key === 'bin' && has('src/main.rs') && !seen.has('src/main.rs') ? [makeRow(pkg.name, 'src/main.rs', true)] : []), ...discovered.flatMap(({ name, rel }) => (seen.has(rel) ? [] : [makeRow(name, rel, defaultTest)]))];
                        });
                        const buildPath = Match.value(pkg.build).pipe(
                            Match.when(false, Function.constUndefined),
                            Match.when(Predicate.isString, (path) => path),
                            Match.orElse(() => (has('build.rs') ? 'build.rs' : undefined)),
                        );
                        const targets = [...(own.lib !== undefined || has('src/lib.rs') ? [libRow] : []), ...scanned];
                        const tested = targets.some(Struct.get('test'));
                        const kinds: readonly TargetKind[] = Array.dedupe([...targets.map(Struct.get('kind')), ...(tested ? (['test'] as const) : [])]);
                        const inheritedReadme = Predicate.isObject(pkg.readme);
                        const readme = inheritedReadme ? workspace?.package?.readme : pkg.readme;
                        const readmes = Match.value(readme)
                            .pipe(
                                Match.when(false, Array.empty<string>),
                                Match.when(Predicate.isString, (at) => [posix.join(inheritedReadme ? cwd : root, at)]),
                                Match.orElse(() => README_NAMES.map((at) => posix.join(root, at))),
                            )
                            .filter(NxWorkspace.isContained);
                        const pathDependencies = dependencies.flatMap(({ path }) => Array.fromNullishOr(path));
                        const installable = kinds.includes('bin') && versioned;
                        const normalizable = dependencies.every(Struct.get('normalizable'));
                        const folders = Array.dedupe([...targets.map(({ srcPath }) => NxWorkspace.normalizeRoot(posix.dirname(srcPath))), ...Array.fromNullishOr(UndefinedOr.map(buildPath, (at) => NxWorkspace.normalizeRoot(posix.dirname(posix.join(root, at)))))]);
                        return [{ name: pkg.name, version, manifestPath, root, publish, versioned, normalizable, installable, dependencies, pathDependencies, targets, kinds, tested, folders, readmes, metadata: pkg.metadata }];
                    },
                }),
            );
            const { targetDir, lockfile, clippyDirs, warningsDenied, unification } = config;
            const lintLibraries = workspace?.metadata?.dylint?.libraries ?? [];
            const linted = lintLibraries.length > 0;
            const dylint = linted && process.platform !== 'win32';
            const [lintFolders, gitLints] = Array.partition(dylint ? lintLibraries : [], (row) => ('path' in row ? Result.succeed(NxWorkspace.normalizeRoot(posix.join(cwd, row.path))) : Result.fail(posix.basename(row.pattern))));
            const resolveLint = Effect.fnUntraced(function* (folder: string) {
                const member = crates.find(({ root }) => root === folder);
                const inputs: NonNullable<TargetConfiguration['inputs']> = member === undefined ? [NxWorkspace.fileset(folder, '**/*'), `!${NxWorkspace.fileset(folder, '**/*.md')}`] : [{ input: 'default', projects: [context.readProjectName(folder, String.kebabToSnake(member.name))] }];
                const extName =
                    member === undefined
                        ? yield* Cache.get(manifestCache, posix.join(folder, manifestName)).pipe(
                              Effect.map((m) => m.package?.name),
                              Effect.orElseSucceed(() => undefined),
                          )
                        : member.name;
                return { name: extName ?? posix.basename(folder), inputs };
            });
            const localLints = yield* Effect.forEach(lintFolders, resolveLint, { concurrency: 'unbounded' });
            const moduleFilesEnvPrefixes = [...gitLints, ...localLints.map(Struct.get('name'))].map((name) => `${name.replaceAll('-', '_').toUpperCase()}_MODULE_FILES_`);
            const shared = { cwd, ...(warningsDenied && { warnings: 'deny' as const }) };
            const lint = (selection: readonly string[], fix: readonly string[] = []) => Array.make({ args: Array.make('clippy', ...fix, ...selection) }, ...(dylint ? [{ args: Array.make('dylint', '--all', '--fail-on-no-libraries', ...fix), passthroughArgs: selection }] : []));
            const profiles = Record.keys(Record.filter(profile, ({ inherits }) => inherits !== undefined));
            const strategy = (name: string): string => profile[name]?.panic ?? UndefinedOr.map(profile[name]?.inherits ?? BUILTIN_PARENTS[name], strategy) ?? 'unwind';
            const strategies = Array.dedupeWith(['release', ...profiles], (left, right) => strategy(left) === strategy(right)).filter((name) => strategy(name) !== strategy('dev'));
            const roots = crates.map(Struct.get('root'));
            const clippyRoots = clippyDirs.length > 0 ? clippyDirs.slice(0, 1).filter(NxWorkspace.isContained) : roots;
            const wsConfigs = Array.cartesianWith(NxWorkspace.ancestorsOrSelf(cwd), [...CargoConfig.files, ...CONFIGS.toolchain], posix.join);
            const toolConfigs = [...CONFIGS.nextest, ...CONFIGS.mutants, ...CONFIGS.insta, ...CONFIGS.dylint].map((name) => posix.join(cwd, name));
            const clippyCandidates = clippyRoots.flatMap((folder) => Array.cartesianWith(NxWorkspace.ancestorsOrSelf(folder), CONFIGS.clippy, posix.join));
            const candidates = Array.dedupe([...wsConfigs, ...toolConfigs, ...clippyCandidates]).map(escapeGlob);
            const found = new Set((yield* glob(candidates)).flat());
            const nearest = (names: readonly string[], folder: string) => Array.cartesianWith(NxWorkspace.ancestorsOrSelf(folder), names, posix.join).filter((file) => found.has(file));
            const rooted = (names: readonly string[]) =>
                names.flatMap((name) => {
                    const at = posix.join(cwd, name);
                    return found.has(at) ? [at] : [];
                });
            const edges = crates.flatMap(({ root, pathDependencies }) => pathDependencies.map((path) => [root, path] as const));
            const graph = Reach(roots, edges);
            const released = new Set(graph.reach(crates.values().filter(Struct.get('installable')).map(Struct.get('root'))));
            const configs = nearest([...CargoConfig.files, ...CONFIGS.toolchain], cwd);
            const nextest = rooted(CONFIGS.nextest);
            const insta = Array.take(rooted(CONFIGS.insta), 1).map((at) => NxWorkspace.fileset(at));
            const mutants = yield* Effect.forEach(rooted(CONFIGS.mutants), (at) => NxWorkspace.decodeFile(Mutants, at, { root: workspaceRoot, parse: Toml.parse }).pipe(Effect.map(({ output }) => ({ input: NxWorkspace.fileset(at), output: Option.fromUndefinedOr(output) })))).pipe(Effect.map(Array.head));
            const sheared = workspace?.metadata?.['cargo-shear'] !== undefined || crates.some(({ metadata }) => metadata?.['cargo-shear'] !== undefined);
            const artifacts = [targetDir].filter(NxWorkspace.isContained);
            const outputs = (products: readonly { readonly folder: readonly string[]; readonly file: string }[], profileName: string) => Array.cartesianWith(artifacts, products, (artifact, { folder, file }) => NxWorkspace.fileset(posix.join(artifact, ...folder, profileName, file)));
            const cargoTarget = (help: string, opts: (typeof runCargo)['options']['Encoded'], extra: Partial<TargetConfiguration> = {}): TargetConfiguration => ({
                executor: executor('cargo'),
                weight: context.cores,
                options: opts,
                inputs: SOURCES,
                metadata: { help: Plugin.help(`cargo ${help} --help`, '--verbose') },
                ...extra,
            });
            const manifests = Array.dedupe([manifest, ...crates.map(Struct.get('manifestPath'))]);
            const lockInputs = [manifest, lockfile].map((at) => NxWorkspace.fileset(at));
            const graphInputs = [...manifests, lockfile, ...configs].map((at) => NxWorkspace.fileset(at));
            const toolchain = [...configs.map((at) => NxWorkspace.fileset(at)), { runtime: 'rustc -vV' }, ...config.overrides('compile')];
            const resolveDir = posix.join(targetDir, 'resolve');
            const owners = [...crates.filter(({ root }) => root === cwd).map(({ name }) => context.readProjectName(cwd, String.kebabToSnake(name))), ...(isProject(cwd) ? [context.readProjectName(cwd)] : [])];
            const resolver = unification === 'workspace' && NxWorkspace.isContained(targetDir) ? Array.take(owners, 1).map((project) => ({ projects: [project], target: context.targetName('resolve') })) : [];
            const resolved = resolver.length > 0;
            const wholeLock = resolved ? lockInputs : [];
            const cached = { ...(resolved && { dependsOn: resolver }), cache: true };
            const identities = (subject: (typeof crates)[number], kinds: readonly TargetKind[] = subject.kinds) => (resolved ? Array.intersection(subject.kinds, kinds).map((kind) => ({ dependentTasksOutputFiles: posix.join(escapeGlob(resolveDir), subject.name, kind) })) : []);
            const patched = Array.dedupe(Record.values(rootManifest.patch ?? {}).flatMap((table) => Record.values(table).flatMap((row) => (Predicate.isObject(row) && row.path !== undefined ? [NxWorkspace.normalizeRoot(posix.join(cwd, row.path))] : []))));
            const shearInputs = [...graphInputs, ...roots.map((root) => NxWorkspace.fileset(root, '**/*.rs')), { runtime: 'cargo shear --version' }];
            const shear = (fix: readonly string[]) => ({ executor: nxExecutor('run'), weight: context.cores, options: { cwd, commands: [Array.make('cargo', 'shear', '--locked', '--deny-warnings', ...fix)] }, inputs: shearInputs, metadata: { help: Plugin.help('cargo shear --help', '--expand') } });
            const dylintInputs = dylint
                ? [
                      ...localLints.flatMap(Struct.get('inputs')),
                      ...crates.filter(({ root }) => lintFolders.includes(root)).flatMap((library) => identities(library, ['lib'])),
                      ...rooted(CONFIGS.dylint).map((at) => NxWorkspace.fileset(at)),
                      ...['DYLINT_LIBRARY_PATH', 'DYLINT_RUSTFLAGS'].map((env) => ({ env })),
                      { runtime: 'cargo dylint --version' },
                  ]
                : [];
            const unresolved = unification === 'workspace' ? graphInputs : lockInputs;
            const workspaceNamedInputs = [...(resolved ? [] : unresolved), ...toolchain, ...patched.map((at) => NxWorkspace.fileset(at, '**/*'))];
            const clean = { cwd, commands: [['cargo', 'clean'] as const], parallelism: false, metadata: { description: 'Removes the build and target folders of the workspace', help: Plugin.help('cargo clean --help', '--dry-run') } };
            const baseUpgrade = [
                { apply: ['cargo', 'upgrade', '--incompatible', 'allow', '--ignore-rust-version', '--recursive=false'] as const, preview: ['cargo', 'upgrade', '--incompatible', 'allow', '--ignore-rust-version', '--recursive=false', '--dry-run'] as const },
                { apply: ['cargo', 'update'] as const, preview: ['cargo', 'update', '--dry-run'] as const },
            ] as const;
            const upgradeCommands = linted ? ([{ apply: ['cargo', 'dylint', 'upgrade', '--auto-correct'] as const }, ...baseUpgrade] as const) : baseUpgrade;
            const workspaceTargets: readonly Plugin['TargetRow'][] = [
                ...(sheared
                    ? [
                          { verb: 'check', merge: true, target: { cache: true, ...shear([]) } },
                          { verb: 'fix', merge: true, target: shear(['--fix']) },
                      ]
                    : []),
                ...(resolved
                    ? [
                          {
                              verb: 'resolve',
                              target: {
                                  executor: executor('resolve'),
                                  cache: true,
                                  inputs: [...graphInputs, ...toolchain],
                                  outputs: [NxWorkspace.fileset(resolveDir)],
                                  options: { cwd, manifest, lockfile, features: FEATURES, packages: Record.fromIterableWith(crates, (crate) => [crate.name, crate.kinds]), outputDir: resolveDir } satisfies (typeof resolveUnits)['options']['Encoded'],
                                  metadata: { description: 'Digests the packages, features, and checksums Cargo compiles into each target kind of every crate', help: Plugin.help('cargo help build', '--unit-graph') },
                              },
                          },
                      ]
                    : []),
                context.upgrade({ options: { cwd, commands: upgradeCommands }, inputs: graphInputs, description: 'Upgrades Cargo dependency requirements and the lockfile', help: 'cargo upgrade --help' }),
            ];
            const manifestRoots = [...manifestsByRoot.keys(), ...roots];
            const projects = Record.fromIterableWith(crates, (crate): readonly [string, Plugin['ProjectDefinition']] => {
                const { name, root, version, versioned, installable, folders, kinds, tested } = crate;
                const uplifted = crate.targets.filter(Struct.get('uplifted'));
                const built = uplifted.length > 0;
                const registry = crate.publish !== null && Predicate.isTupleOf(crate.publish, 1) && crate.publish[0] !== 'crates-io' ? crate.publish[0] : undefined;
                const registryFlags = registry === undefined ? [] : ['--registry', registry];
                const nx = { implicitDependencies: [], platforms: [], tags: [], targets: {}, ...crate.metadata?.nx };
                const benchmarks = crate.targets.flatMap((target) => (target.kind === 'bench' ? [{ name: target.name, profile: Option.getOrElse(decodeHarness(target.name), () => 'timing' as const) }] : []));
                const durable = benchmarks.some((row) => row.profile !== 'timing') || crate.dependencies.some((dep) => dep.name === 'criterion');
                const benchProfiles = Array.dedupe(benchmarks.map(Struct.get('profile')));
                const suites = crate.targets.some(({ kind, test }) => kind === 'example' && test) ? crate.targets.flatMap((target) => (target.kind === 'test' && target.test ? ['--test', target.name] : [])) : ['--tests'];
                const features = [...(kinds.includes('lib') ? ['--lib'] : []), '--bins', ...(tested || kinds.includes('bench') ? [...suites, '--benches'] : []), ...FEATURES];
                const releaseProfile = installable && profiles.includes('dist') ? 'dist' : 'release';
                const reached = new Set(graph.reach([root]));
                const linked = crates.filter((other) => other !== crate && reached.has(other.root));
                const implied = Reach.from([crate], ({ metadata }) => crates.filter((other) => metadata?.nx?.implicitDependencies?.includes(String.kebabToSnake(other.name)) === true), true);
                const compiled = (...read: readonly TargetKind[]) => [...SOURCES, ...identities(crate, read), ...implied.flatMap((other) => identities(other))];
                const selected = { ...shared, packages: { [name]: root }, ...(unification === 'selected' && { batchGroup: name }) };
                const dylintSelected = { ...selected, ...(Array.isReadonlyArrayNonEmpty(moduleFilesEnvPrefixes) && { moduleFilesEnvPrefixes }) };
                const bundle = Record.fromIterableWith([...linked, crate], (held) => [held.name, held.root]);
                const products = uplifted.flatMap((target) =>
                    target.crateTypes.flatMap((type) =>
                        config.targets.flatMap(({ folder, spec }) => {
                            const os = Match.value(spec).pipe(
                                Match.when(undefined, () => process.platform),
                                Match.when(
                                    (s) => s.includes('windows'),
                                    () => 'win32',
                                ),
                                Match.when(
                                    (s) => s.includes('apple') || s.includes('darwin'),
                                    () => 'darwin',
                                ),
                                Match.when(
                                    (s) => s.includes('wasm'),
                                    () => 'wasm',
                                ),
                                Match.orElse(() => 'linux'),
                            );
                            const pair = os === 'win32' && type === 'staticlib' && spec?.includes('gnu') === true ? (['lib', '.a'] as const) : ARTIFACTS[os]?.[type];
                            return pair === undefined ? [] : [{ folder, file: `${pair[0]}${type === 'bin' ? target.name : target.name.replaceAll('-', '_')}${pair[1]}` }];
                        }),
                    ),
                );
                const projectName = String.kebabToSnake(name);
                const doctested = crate.targets.some(Struct.get('doctest'));
                const nextested = nextest.length > 0 && tested;
                const mutated = crates.flatMap((other) => (crate.pathDependencies.includes(other.root) && other.versioned && !other.targets.some(Struct.get('test')) ? [other.name] : []));
                const mutation = (tested && Array.isReadonlyArrayNonEmpty(mutated) ? mutants : Option.none()).pipe(Option.map(({ input, output }) => ({ input, folder: Option.map(output, (at) => posix.join(at, projectName)) })));
                const snapshots = crate.dependencies.some((dep) => dep.name === 'insta') ? [...insta, ...['INSTA_UPDATE', 'INSTA_FORCE_UPDATE', 'INSTA_FORCE_PASS', 'INSTA_REQUIRE_FULL_MATCH', 'INSTA_GLOB_FILTER', 'INSTA_WORKSPACE_ROOT'].map((env) => ({ env }))] : [];
                const packable = versioned && crate.normalizable && linked.every((other) => other.normalizable && other.publish?.length !== 0);
                const packed = packable ? artifacts.map((artifact) => NxWorkspace.fileset(posix.join(artifact, 'package', `${name}-${version}.crate`))) : [];
                const lintInputs = [...Array.take(nearest(CONFIGS.clippy, clippyDirs[0] ?? root), 1).map((at) => NxWorkspace.fileset(at)), { env: 'CLIPPY_CONF_DIR' }, ...dylintInputs];
                const selection = [...features, ...COMPILER_FLAGS];
                const benchOutputDir = context.resolveOutput(options.benchOutputPath ?? posix.join(targetDir, 'bench', '{projectName}'), root, projectName);
                const benchRows = Array.match(benchmarks, {
                    onEmpty: () => [],
                    onNonEmpty: (targets) => [
                        durable
                            ? Plugin.bench(context, { weight: context.cores, inputs: [...SOURCES, ...wholeLock, ...config.overrides('run')], options: { cwd, package: name, targets, outputDir: benchOutputDir }, configurations: Record.fromIterableWith(benchProfiles, (mode) => [mode, { profile: mode }]) })
                            : { verb: 'bench', target: cargoTarget('bench', { ...selected, commands: [{ args: Array.make('bench', '--locked', '--benches') }] }, { cache: false, parallelism: false, inputs: [...SOURCES, ...wholeLock, ...config.overrides('run')] }) },
                    ],
                });
                const buildConfigs = Record.map({ ...Record.fromIterableBy(profiles, Function.identity), release: releaseProfile }, (held) => ({ commands: [{ args: Array.make('build', ...COMPILER_FLAGS, '--profile', held) }], outputs: outputs(products, held) }));
                const nextestCmd = {
                    args: Array.make('nextest', 'run', '--locked', ...FEATURES, '--cargo-message-format', 'json-diagnostic-rendered-ansi', '--message-format', 'libtest-json-plus', '--message-format-version', '0.1'),
                    env: { NEXTEST_EXPERIMENTAL_LIBTEST_JSON: '1', NEXTEST_FAILURE_OUTPUT: 'never' },
                    expectTestSuites: true,
                };
                const testCommands = nextested
                    ? Array.make(nextestCmd, ...(doctested ? [{ args: Array.make('test', '--doc', '--locked', '--no-fail-fast', ...FEATURES) }] : []))
                    : Array.make({ args: nextest.length > 0 ? Array.make('test', '--doc', '--locked', '--no-fail-fast', ...FEATURES) : Array.make('test', '--locked', '--no-fail-fast', ...FEATURES) });
                const mutantsConfig = Option.match(mutation, {
                    onNone: () => ({}),
                    onSome: ({ folder }) => {
                        const base = Option.getOrElse(folder, () => '.');
                        const out = Option.liftPredicate(relativize(resolve(directory, base, 'mutants.out')), NxWorkspace.isContained);
                        const args = Array.make('mutants', ...mutated.flatMap((held) => ['--package', held]), '--test-package', name, ...Option.match(folder, { onNone: Array.empty<string>, onSome: (at) => ['--output', at] }));
                        return {
                            mutants: {
                                packages: {},
                                commands: [{ args }],
                                outputs: out.pipe(
                                    Option.map((at) => NxWorkspace.fileset(at)),
                                    Option.toArray,
                                ),
                            },
                        };
                    },
                });
                const testInputs = [
                    ...compiled('lib', 'bin', 'example', 'test'),
                    ...(tested ? [] : wholeLock),
                    ...config.overrides('run'),
                    ...(doctested ? config.overrides('rustdoc') : []),
                    ...snapshots,
                    ...mutation.pipe(Option.map(Struct.get('input')), Option.toArray),
                    ...(nextested ? [...nextest.map((at) => NxWorkspace.fileset(at)), { env: 'NEXTEST_PROFILE' }, { runtime: 'cargo nextest --version' }] : []),
                ];
                const snapConfig = { commands: [{ args: Array.make('tree', '--locked', '--depth', '0') }, { args: Array.make('insta', 'test', ...FEATURES, '--test-runner', 'nextest', '--disable-nextest-doctest', '--check', '--unreferenced', 'reject') }] };
                const testConfigs = { ...(nextested && snapshots.length > 0 && { snapshots: snapConfig }), ...mutantsConfig };
                const checkConfigs = { clippy: { commands: [{ args: Array.make('clippy', ...selection) }] }, ...Record.fromIterableWith(released.has(root) ? strategies : [], (panicked) => [panicked, { commands: lint([...features, '--profile', panicked, ...COMPILER_FLAGS]) }]) };
                const packInputs = [...SOURCES, ...wholeLock, ...Array.dedupe([crate, ...linked].flatMap(Struct.get('readmes'))).map((at) => NxWorkspace.fileset(at))];
                const rows: readonly Plugin['TargetRow'][] = [
                    ...benchRows,
                    ...(built ? [{ verb: 'build', target: cargoTarget('build', { ...selected, commands: [{ args: Array.make('build', ...FEATURES, ...COMPILER_FLAGS) }], outputs: outputs(products, 'debug') }, { ...(artifacts.length > 0 && cached), inputs: compiled('lib', 'bin'), configurations: buildConfigs }) }] : []),
                    ...(tested || doctested
                        ? [
                              {
                                  verb: 'test',
                                  ...(crate.dependencies.some((dependency) => dependency.name === 'proptest') && { sampling: { environment: 'PROPTEST_RNG_SEED' } }),
                                  target: cargoTarget(nextested ? 'nextest run' : 'test', { ...selected, commands: testCommands }, { ...cached, inputs: testInputs, configurations: testConfigs }),
                              },
                          ]
                        : []),
                    {
                        verb: 'check',
                        merge: sheared && root === cwd,
                        target: cargoTarget(
                            'clippy',
                            { ...dylintSelected, commands: [...lint(selection), ...(built ? [{ args: Array.make('doc', '--no-deps', ...FEATURES, ...COMPILER_FLAGS) }] : [])] },
                            { ...cached, inputs: [...compiled('lib', 'bin', 'test', 'bench'), ...(built ? config.overrides('rustdoc') : []), ...lintInputs], configurations: checkConfigs },
                        ),
                    },
                    { verb: 'fix', merge: sheared && root === cwd, target: cargoTarget('clippy --fix', { ...dylintSelected, commands: lint(['--allow-dirty', ...selection], ['--fix']) }, { inputs: [...SOURCES, ...wholeLock, ...lintInputs] }) },
                    ...(installable ? [{ verb: 'install', target: cargoTarget('install', { cwd, commands: [{ args: Array.make('install', '--path', posix.relative(cwd, root) || '.', ...COMPILER_FLAGS, '--profile', releaseProfile) }] }, { inputs: [...SOURCES, ...wholeLock] }) }] : []),
                    ...(packed.length > 0 ? [{ verb: 'pack', release: true, target: cargoTarget('package', { cwd, packages: bundle, batchGroup: name, commands: [{ args: Array.make('package', '--no-verify', '--locked') }] }, { weight: 1, cache: true, inputs: packInputs, outputs: packed }) }] : []),
                    ...(root === cwd ? workspaceTargets : []),
                ];
                const baseDefault =
                    getNamedInputs(join(workspaceRoot, root), context)['default'] ??
                    (folders.includes(root) ? ['{projectRoot}/**/*', '!{projectRoot}/**/*.md'] : [posix.join('{projectRoot}', manifestName), ...folders.flatMap((folder) => [NxWorkspace.fileset(folder, '**/*'), `!${NxWorkspace.fileset(folder, '**/*.md')}`])]);
                const publishOpts = {
                    cwd,
                    commands: [Array.make('cargo', 'publish', '--package', name, ...registryFlags, '--locked')] as const,
                    preview: [Array.make('cargo', 'publish', ...Record.keys(bundle).flatMap((held) => ['--package', held]), ...registryFlags, '--dry-run', '--locked')] as const,
                    credentials: [registry === undefined ? 'CARGO_REGISTRY_TOKEN' : `CARGO_REGISTRIES_${String.kebabToSnake(registry).toUpperCase()}_TOKEN`],
                };
                const publishTargets = packable && crate.publish?.length !== 0 ? [context.publish({ weight: context.cores, options: publishOpts, help: 'cargo publish --help' })] : [];
                return [
                    root,
                    {
                        name: projectName,
                        metadata: { ...(nx.platforms.length > 0 && { platforms: nx.platforms }), ...Struct.pick(nx, ['host']) },
                        namedInputs: { default: [...baseDefault, ...workspaceNamedInputs] },
                        implicitDependencies: [...nx.implicitDependencies.filter(Predicate.not(isForeignProject)), ...Array.dedupe(Array.intersection(crate.pathDependencies, manifestRoots)).map(NxWorkspace.projectAt)],
                        ...(versioned && { release: { version: { versionActionsOptions: { workspace: manifest, ...(registry !== undefined && { registry }) } } } }),
                        ...(nx.tags.length > 0 && { tags: Array.dedupe(nx.tags) }),
                        clean: root === cwd ? clean : { cwd, commands: [['cargo', 'clean', '--package', name, '--locked']], parallelism: false, metadata: Struct.pick(clean.metadata, ['help']) },
                        targets: [...rows, ...Record.toEntries(nx.targets).map(([key, target]) => ({ name: key, target })), ...publishTargets],
                    },
                ];
            });

            const listingDirs = workspace?.members === undefined ? roots.map(escapeGlob) : [...(rootManifest.package === undefined ? [] : [escapeGlob(cwd)]), ...workspace.members.map((member) => posix.join(escapeGlob(cwd), member))];
            const staticSources = [manifest, posix.join(cwd, 'project.json'), posix.join(cwd, NxWorkspace.MANIFESTS[0]), ...crates.map(Struct.get('manifestPath')), ...lintFolders.map((folder) => posix.join(folder, manifestName))].map(escapeGlob);
            const sources = Array.dedupe([...staticSources, ...ancestral(manifest), ...(workspace?.members ?? []).map((pattern) => posix.join(escapeGlob(cwd), pattern, manifestName)), ...candidates]);
            const listings = Array.dedupe(listingDirs.map((dir) => posix.join(dir, '{src/main.rs,src/lib.rs,src/bin/*.rs,src/bin/*/main.rs,examples/*.rs,examples/*/main.rs,tests/*.rs,tests/*/main.rs,benches/*.rs,benches/*/main.rs,build.rs}')));
            const foreignEdges = crates.flatMap(({ root, metadata }) => (metadata?.nx?.implicitDependencies ?? []).flatMap((target) => (isForeignProject(target) ? [{ source: root, target, type: DependencyType.implicit } satisfies RawProjectGraphDependency] : [])));
            return { manifest, manifests, result: { projects: { ...(isProject(cwd) && !roots.includes(cwd) && { [cwd]: { clean, targets: workspaceTargets } }), ...projects }, edges: foreignEdges, sources, listings, installed: config.installed, environment: CargoConfig.environment } };
        });

        const findOwner = Effect.fnUntraced(function* (file: string) {
            const dir = NxWorkspace.normalizeRoot(posix.dirname(file));
            const self = yield* Cache.get(manifestCache, file).pipe(Effect.option);
            const explicit = Option.flatMap(self, (m) => (m.workspace === undefined ? Option.map(Option.fromUndefinedOr(m.package?.workspace), (ws) => NxWorkspace.normalizeRoot(posix.join(dir, ws, posix.basename(file)))) : Option.some(file)));
            const findAncestor = Effect.fnUntraced(function* () {
                const ancestorPaths = NxWorkspace.ancestors(dir).flatMap((anc) => Array.fromNullishOr(manifestsByRoot.get(anc)).map((at) => ({ anc, at })));
                const ancestors = Array.getSomes(
                    yield* Effect.forEach(
                        ancestorPaths,
                        ({ anc, at }) =>
                            Cache.get(manifestCache, at).pipe(
                                Effect.map((m) => ({ anc, at, m })),
                                Effect.option,
                            ),
                        { concurrency: 'unbounded' },
                    ),
                );
                return Array.findFirst(ancestors, ({ m }) => m.workspace !== undefined).pipe(
                    Option.filter(({ anc, m }) => !isExcluded(NxWorkspace.normalizeRoot(posix.relative(anc, dir)), globMatchers(m.workspace?.exclude))),
                    Option.map(Struct.get('at')),
                    Option.getOrElse(() => file),
                );
            });
            return [file, yield* Option.match(explicit, { onSome: Effect.succeed, onNone: findAncestor })] as const;
        });
        const owned = yield* Effect.forEach(missed.map(NxWorkspace.normalizeRoot), findOwner, { concurrency: 'unbounded' });
        const evalOne = (at: string) =>
            evaluateWorkspace(at).pipe(
                Effect.result,
                Effect.map((reading) => [at, reading] as const),
            );
        const evaluated = yield* Effect.forEach(Array.dedupe(owned.map(([, owner]) => owner)), evalOne, { concurrency: 'unbounded' });
        const readings = Record.fromEntries(
            evaluated.flatMap(([owner, reading]) => Result.match(reading, { onFailure: () => Array.dedupe([owner, ...owned.flatMap(([file, held]) => (held === owner ? [file] : []))]).map((at) => [at, reading] as const), onSuccess: ({ manifests }) => manifests.map((at) => [at, reading] as const) })),
        );
        const unclaimed = owned.flatMap(([file]) => (file in readings ? [] : [file]));
        const byFile = { ...readings, ...Record.fromEntries(yield* Effect.forEach(unclaimed, evalOne, { concurrency: 'unbounded' })) };
        return (file: string) =>
            UndefinedOr.map(byFile[NxWorkspace.normalizeRoot(file)], (reading) => Effect.fromResult(reading).pipe(Effect.map(({ manifest, result }) => (manifest === NxWorkspace.normalizeRoot(file) ? result : { sources: Array.dedupe([escapeGlob(file), escapeGlob(manifest), ...ancestral(file)]) }))));
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
