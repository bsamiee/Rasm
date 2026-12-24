import { existsSync, globSync } from 'node:fs';
import { join, posix, resolve } from 'node:path';
import process from 'node:process';
import { DependencyType, escapeGlob, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { getNamedInputs, mergeTargetConfigurations } from '@nx/devkit/internal';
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
const CONFIGS = { cargo: ['.cargo/config', '.cargo/config.toml'], toolchain: ['rust-toolchain.toml', 'rust-toolchain'], clippy: ['.clippy.toml', 'clippy.toml'], dylint: ['dylint.toml'], nextest: ['.config/nextest.toml'], mutants: ['.cargo/mutants.toml'], insta: ['.config/insta.yaml', 'insta.yaml', '.insta.yaml'] };
const TARGET_KINDS = [
    ['bin', 'autobins', 'src/bin', true, true],
    ['example', 'autoexamples', 'examples', false, false],
    ['test', 'autotests', 'tests', true, false],
    ['bench', 'autobenches', 'benches', false, true],
] as const;
const INTERMEDIATES: readonly string[] = ['lib', 'rlib', 'proc-macro'];
const README_NAMES = ['README.md', 'README.txt', 'README'] as const;
const DEP_TABLES = { dependencies: null, 'dev-dependencies': 'dev', dev_dependencies: 'dev', 'build-dependencies': 'build', build_dependencies: 'build' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const OptStr = Schema.optionalKey(Schema.String);
const OptBool = Schema.optionalKey(Schema.Boolean);
const OptStrings = Schema.Array(Schema.String).pipe(Schema.optionalKey);
const WsFlag = Schema.Struct({ workspace: Schema.Literal(true) });
const DepRows = Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Struct({ ...Struct.Record(['package', 'version', 'path', 'git'], OptStr), workspace: OptBool })]));
const DepTable = Schema.optionalKey(DepRows);
const DepGroups = Schema.Struct(Record.map(DEP_TABLES, () => DepTable));
const TargetEntry = Schema.Struct({ ...Struct.Record(['name', 'path'], OptStr), ...Struct.Record(['test', 'doctest', 'bench', 'doc', 'proc-macro', 'proc_macro'], OptBool), ...Struct.Record(['crate-type', 'crate_type'], OptStrings) });
const Publish = Schema.Union([Schema.Boolean, Schema.Array(Schema.String)]);
const Readme = Schema.Union([Schema.Boolean, Schema.String]);
const ShearField = { 'cargo-shear': Schema.optionalKey(Schema.Unknown) };
const CargoManifest = Schema.Struct({
    ...DepGroups.fields,
    ...Struct.Record(['bin', 'example', 'test', 'bench'], Schema.Array(TargetEntry).pipe(Schema.optionalKey)),
    lib: Schema.optionalKey(TargetEntry),
    target: Schema.optionalKey(Schema.Record(Schema.String, DepGroups)),
    patch: Schema.optionalKey(Schema.Record(Schema.String, DepRows)),
    profile: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)),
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
                            ...Struct.Record(['implicitDependencies', 'tags'], OptStrings),
                            platforms: Schema.Array(NxWorkspace.Platform).pipe(Schema.optionalKey),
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
    nodes: Effect.fnUntraced(function* (_missed, context) {
        const { workspaceRoot, configFiles, options, executor, nxExecutor, isProject, relativize, glob } = context;
        const benchmarking = yield* Effect.promise(() => import('#/executors/bench/executor'));
        const decodeHarness = Schema.decodeUnknownOption(benchmarking.bench.Harness);
        const normalizedAll = configFiles.map(NxWorkspace.normalizeRoot);
        const manifestsByRoot = new Map(normalizedAll.map((file) => [NxWorkspace.normalizeRoot(posix.dirname(file)), file] as const));
        const manifestCache = yield* Cache.make({ capacity: normalizedAll.length + 16, lookup: (file: string) => NxWorkspace.decodeFile(CargoManifest, file, { root: workspaceRoot, parse: Toml.parse }) });
        const decoded = new Map(Array.getSomes(yield* Effect.forEach(normalizedAll, (at) => Cache.get(manifestCache, at).pipe(Effect.option, Effect.map(Option.map((held) => [at, held] as const))), { concurrency: 'unbounded' })));

        const evaluateWorkspace = Effect.fnUntraced(function* (manifest: string) {
            const cwd = NxWorkspace.normalizeRoot(posix.dirname(manifest));
            const manifestName = posix.basename(manifest);
            const directory = resolve(workspaceRoot, cwd);
            const readFile = (at: string) => NxWorkspace.read(resolve(workspaceRoot, at));
            const [rootManifest, config] = yield* Effect.all([Cache.get(manifestCache, manifest), CargoConfig.load(workspaceRoot, cwd, readFile, context.env)], { concurrency: 'unbounded' });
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

            const members = Reach.from(directFiles, (at) =>
                (workspace === undefined ? [] : extractDependencies(decoded.get(at) ?? {}, NxWorkspace.normalizeRoot(posix.dirname(at)), cwd, workspace.dependencies)).flatMap(({ path }) => {
                    const rel = NxWorkspace.normalizeRoot(posix.relative(cwd, path ?? '..'));
                    return NxWorkspace.isContained(rel) && !isExcluded(rel, excludes) ? Array.fromNullishOr(manifestsByRoot.get(posix.join(cwd, rel))).filter((held) => decoded.get(held)?.workspace === undefined) : [];
                }),
            );

            const crates = (yield* Effect.forEach(members, (at) => Cache.get(manifestCache, at).pipe(Effect.map((own) => [at, own] as const)), { concurrency: 'unbounded' })).flatMap(([manifestPath, own]) =>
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
                        const libRow = {
                            kind: 'lib' as const,
                            crateTypes: libTypes,
                            name: (own.lib?.name ?? pkg.name).replaceAll('-', '_'),
                            srcPath: posix.join(root, NxWorkspace.normalizeRoot(own.lib?.path ?? 'src/lib.rs')),
                            test: own.lib?.test ?? true,
                            doctest: libDoctest,
                            bench: own.lib?.bench ?? true,
                            doc: own.lib?.doc ?? true,
                        };
                        const scanned = TARGET_KINDS.flatMap(([key, auto, dir, defaultTest, defaultBench]) => {
                            const declared = own[key] ?? [];
                            const defaultDoc = key === 'bin';
                            const makeRow = (name: string, rel: string, test: boolean, bench: boolean, doc: boolean, crateTypes: readonly string[] = ['bin']) => ({ kind: key, crateTypes, name, srcPath: posix.join(root, rel), rel, test, doctest: false, bench, doc });
                            const explicit = declared.map((entry) => {
                                const targetNameOf = entry.name ?? pkg.name;
                                const rel = NxWorkspace.normalizeRoot(entry.path ?? [...(key === 'bin' && targetNameOf === pkg.name ? ['src/main.rs'] : []), posix.join(dir, `${targetNameOf}.rs`)].find(has) ?? posix.join(dir, targetNameOf, 'main.rs'));
                                return makeRow(targetNameOf, rel, entry.test ?? defaultTest, entry.bench ?? defaultBench, entry.doc ?? defaultDoc, entry['crate-type'] ?? entry.crate_type);
                            });
                            const seen = new Set(explicit.map(Struct.get('rel')));
                            const enabled = pkg[auto] ?? (edition !== '2015' || declared.length === 0);
                            const discovered = enabled ? globSync(['*.rs', '*/main.rs'], { cwd: join(absRoot, dir) }).map((at) => ({ name: at.replace(/[\/\\]main\.rs$|\.rs$/v, ''), rel: NxWorkspace.normalizeRoot(posix.join(dir, at)) })) : [];
                            return [...explicit, ...(enabled && key === 'bin' && has('src/main.rs') && !seen.has('src/main.rs') ? [makeRow(pkg.name, 'src/main.rs', true, true, true)] : []), ...discovered.flatMap(({ name, rel }) => (seen.has(rel) ? [] : [makeRow(name, rel, defaultTest, defaultBench, defaultDoc)]))];
                        });
                        const script = Predicate.isString(pkg.build) ? pkg.build : ['build.rs'].find((at) => pkg.build !== false && has(at));
                        const targets = [...(own.lib !== undefined || has('src/lib.rs') ? [libRow] : []), ...scanned];
                        const tested = targets.some(({ kind, test }) => kind !== 'example' && test);
                        const kinds = new Set(targets.map(Struct.get('kind')));
                        const inheritedReadme = Predicate.isObject(pkg.readme);
                        const readme = inheritedReadme ? workspace?.package?.readme : pkg.readme;
                        const readmes = (Predicate.isString(readme) ? [posix.join(inheritedReadme ? cwd : root, readme)] : (readme === false ? [] : README_NAMES).map((at) => posix.join(root, at))).filter(NxWorkspace.isContained);
                        const pathDependencies = dependencies.flatMap(({ path }) => Array.fromNullishOr(path));
                        const installable = kinds.has('bin') && versioned;
                        const normalizable = dependencies.every(Struct.get('normalizable'));
                        const folders = Array.dedupe([...targets.map(Struct.get('srcPath')), ...Array.fromNullishOr(script).map((at) => posix.join(root, at))].map((at) => NxWorkspace.normalizeRoot(posix.dirname(at))));
                        return [{ name: pkg.name, version, manifestPath, root, publish, versioned, normalizable, installable, dependencies, pathDependencies, targets, kinds, tested, folders, readmes, metadata: pkg.metadata }];
                    },
                }),
            );
            const { targetDir, lockfile, clippyDirs, warningsDenied, unification } = config;
            const resolveDir = posix.join(targetDir, 'resolve');
            const lockContained = NxWorkspace.isContained(lockfile);
            const roots = crates.map(Struct.get('root'));
            const resolved = unification === 'workspace' && NxWorkspace.isContained(targetDir) && lockContained && (isProject(cwd) || roots.includes(cwd));
            const identity = (folder: string, features: 'product' | 'development') => (resolved ? [{ dependentTasksOutputFiles: posix.join(escapeGlob(resolveDir), escapeGlob(folder), features) }] : []);
            const lintLibraries = workspace?.metadata?.dylint?.libraries ?? [];
            const linted = lintLibraries.length > 0;
            const dylint = linted && process.platform !== 'win32';
            const [lintFolders, gitLints] = Array.partition(dylint ? lintLibraries : [], (row) => ('path' in row ? Result.succeed(NxWorkspace.normalizeRoot(posix.join(cwd, row.path))) : Result.fail(posix.basename(row.pattern))));
            const localLints = yield* Effect.forEach(
                lintFolders,
                Effect.fnUntraced(function* (folder) {
                    const held = yield* Cache.get(manifestCache, posix.join(folder, manifestName)).pipe(Effect.option);
                    const name = Option.getOrUndefined(held)?.package?.name ?? posix.basename(folder);
                    const lintProject = context.readProjectName(folder, String.kebabToSnake(name));
                    const inputs: NonNullable<TargetConfiguration['inputs']> = roots.includes(folder)
                        ? [{ input: 'default', projects: [lintProject] }, { input: 'default', projects: [lintProject], dependencies: true }, ...identity(folder, 'product')]
                        : [NxWorkspace.fileset(folder, '**/*'), `!${NxWorkspace.fileset(folder, '**/*.md')}`];
                    return { name, inputs };
                }),
                { concurrency: 'unbounded' },
            );
            const moduleFilesEnvPrefixes = [...gitLints, ...localLints.map(Struct.get('name'))].map((name) => `${name.replaceAll('-', '_').toUpperCase()}_MODULE_FILES_`);
            const shared = { cwd, ...(warningsDenied && { warnings: 'deny' as const }) };
            const clippyConfigured = clippyDirs.length > 0;
            const clippyFixed = clippyDirs
                .slice(0, 1)
                .filter(NxWorkspace.isContained)
                .flatMap((folder) => CONFIGS.clippy.map((name) => posix.join(folder, name)));
            const installConfigProbes = (folder: string) =>
                Array.cartesianWith(
                    Array.takeWhile(NxWorkspace.ancestorsOrSelf(folder), (at) => at !== cwd),
                    CONFIGS.cargo,
                    posix.join,
                );
            const wsConfigs = [...config.candidates, ...Array.cartesianWith(NxWorkspace.ancestorsOrSelf(cwd), CONFIGS.toolchain, posix.join)];
            const installCandidates = crates.filter(Struct.get('installable')).flatMap(({ root }) => installConfigProbes(root));
            const toolConfigs = [...CONFIGS.dylint, ...CONFIGS.nextest, ...CONFIGS.mutants, ...CONFIGS.insta].map((name) => posix.join(cwd, name));
            const clippyCandidates = clippyConfigured ? clippyFixed : roots.flatMap((folder) => Array.cartesianWith(NxWorkspace.ancestorsOrSelf(folder), CONFIGS.clippy, posix.join));
            const candidates = Array.dedupe([...wsConfigs, ...installCandidates, ...toolConfigs, ...clippyCandidates]).map(escapeGlob);
            const found = new Set((yield* glob(candidates)).flat());
            const installConfigs = new Map(
                yield* Effect.forEach(
                    crates.filter(({ installable, root }) => installable && installConfigProbes(root).some((file) => found.has(file))),
                    ({ root }) => CargoConfig.load(workspaceRoot, cwd, readFile, context.env, root).pipe(Effect.map((held) => [root, held] as const)),
                    { concurrency: 'unbounded' },
                ),
            );
            const nearest = (names: readonly string[], folder: string) => Array.cartesianWith(NxWorkspace.ancestorsOrSelf(folder), names, posix.join).filter((file) => found.has(file));
            const rooted = (names: readonly string[]) => names.map((name) => posix.join(cwd, name)).filter((at) => found.has(at));
            const edges = crates.flatMap(({ root, pathDependencies }) => pathDependencies.map((path) => [root, path] as const));
            const graph = Reach(roots, edges);
            const toolchainConfig = Array.take(nearest(CONFIGS.toolchain, cwd), 1);
            const configs = Array.dedupe([...config.files, ...toolchainConfig]);
            const nextest = rooted(CONFIGS.nextest);
            const insta = Array.take(rooted(CONFIGS.insta), 1).map((at) => NxWorkspace.fileset(at));
            const mutants = yield* Effect.forEach(rooted(CONFIGS.mutants), (at) => NxWorkspace.decodeFile(Mutants, at, { root: workspaceRoot, parse: Toml.parse }).pipe(Effect.map(({ output }) => ({ input: NxWorkspace.fileset(at), output: Option.fromUndefinedOr(output) })))).pipe(Effect.map(Array.head));
            const sheared = workspace?.metadata?.['cargo-shear'] !== undefined || crates.some(({ metadata }) => metadata?.['cargo-shear'] !== undefined);
            const artifacts = [targetDir].filter(NxWorkspace.isContained);
            const identified = resolved ? { dependsOn: [{ projects: [NxWorkspace.projectAt(cwd)], target: context.targetName('resolve') }] } : {};
            const cargoTarget = (help: string, opts: (typeof runCargo)['options']['Encoded'], extra: Partial<TargetConfiguration> = {}): TargetConfiguration => ({
                executor: executor('cargo'),
                weight: context.cores,
                options: opts,
                inputs: SOURCES,
                metadata: { help: Plugin.help(`cargo ${help} --help`, '--verbose') },
                ...identified,
                ...extra,
            });
            const manifests = Array.dedupe([manifest, ...crates.map(Struct.get('manifestPath'))]);
            const lockFiles = lockContained ? [lockfile] : [];
            const graphInputs = [...manifests, ...lockFiles, ...configs].map((at) => NxWorkspace.fileset(at));
            const toolchain = [{ runtime: 'rustc -vV' }, ...config.overrides('compile')];
            const linker = process.platform === 'linux' ? [{ runtime: 'cc -print-file-name=libc.so.6' }, { runtime: 'cc -print-file-name=libgcc_s.so.1' }] : [];
            const patched = Record.values(rootManifest.patch ?? {}).flatMap((table) => Record.values(table).flatMap((row) => (Predicate.isObject(row) && row.path !== undefined ? [NxWorkspace.fileset(NxWorkspace.normalizeRoot(posix.join(cwd, row.path)), '**/*')] : [])));
            const lockInputs = [...(unification === 'workspace' ? manifests : [manifest]), ...lockFiles];
            const workspaceNamedInputs = [...[...(resolved ? [] : lockInputs), ...configs].map((at) => NxWorkspace.fileset(at)), ...patched, ...toolchain, ...linker];
            const shearInputs = [...graphInputs, ...roots.map((root) => NxWorkspace.fileset(root, '**/*.rs')), { runtime: 'cargo shear --version' }];
            const shear = (fix: readonly string[]) => ({ executor: nxExecutor('run'), options: { cwd, commands: [Array.make('cargo', 'shear', '--locked', '--deny-warnings', ...fix)] }, inputs: shearInputs, metadata: { help: Plugin.help('cargo shear --help', '--expand') } });
            const dylintInputs = dylint ? [...localLints.flatMap(Struct.get('inputs')), ...rooted(CONFIGS.dylint).map((at) => NxWorkspace.fileset(at)), ...['DYLINT_LIBRARY_PATH', 'DYLINT_RUSTFLAGS'].map((env) => ({ env })), { runtime: 'cargo dylint --version' }] : [];
            const clean = { cwd, commands: [['cargo', 'clean'] as const], parallelism: false, metadata: { description: 'Removes the build and target folders of the workspace', help: Plugin.help('cargo clean --help', '--dry-run') } };
            const baseUpgrade = [
                { apply: ['cargo', 'upgrade', '--incompatible', 'allow', '--ignore-rust-version', '--recursive=false'] as const, preview: ['cargo', 'upgrade', '--incompatible', 'allow', '--ignore-rust-version', '--recursive=false', '--dry-run'] as const },
                { apply: ['cargo', 'update'] as const, preview: ['cargo', 'update', '--dry-run'] as const },
            ] as const;
            const upgradeCommands = linted ? ([{ apply: ['cargo', 'dylint', 'upgrade', '--auto-correct'] as const }, ...baseUpgrade] as const) : baseUpgrade;
            const resolution: TargetConfiguration<(typeof resolveUnits)['options']['Encoded']> = {
                executor: executor('resolve'),
                cache: true,
                inputs: [...graphInputs, ...patched, ...toolchain],
                outputs: [NxWorkspace.fileset(resolveDir)],
                options: { cwd, outputDir: resolveDir },
                metadata: { description: 'Digests what Cargo resolves for each crate, which keys its tasks in place of the lockfile', help: Plugin.help('cargo help build', '--unit-graph') },
            };
            const workspaceTargets: readonly Plugin['TargetRow'][] = [
                ...(sheared
                    ? [
                          { verb: 'check', portable: true, merge: true, technology: 'cargo-shear', target: { cache: true, ...shear([]) } },
                          { verb: 'fix', merge: true, technology: 'cargo-shear', target: shear(['--fix']) },
                      ]
                    : []),
                ...(resolved ? [{ verb: 'resolve', target: resolution }] : []),
                context.upgrade({ options: { cwd, commands: upgradeCommands }, inputs: graphInputs, description: 'Upgrades Cargo dependency requirements and the lockfile', help: 'cargo upgrade --help' }),
            ];
            const manifestRoots = [...manifestsByRoot.keys(), ...roots];
            const projects = Record.fromIterableWith(crates, (crate): readonly [string, Plugin['ProjectDefinition']] => {
                const { name, root, version, versioned, installable, folders, kinds, tested } = crate;
                const built = kinds.has('lib') || kinds.has('bin');
                const products = crate.targets.flatMap((target) => ((target.kind === 'lib' || target.kind === 'bin') && Array.difference(target.crateTypes, INTERMEDIATES).length > 0 ? [target.name] : []));
                const produced = (profileName: string) => Array.cartesian(artifacts, config.targetFolders).flatMap(([artifact, folder]) => products.flatMap((product) => [product, `${product}.!(d)`, `lib${product}.!(d)`].map((file) => NxWorkspace.fileset(artifact, folder, profileName, file))));
                const registry = crate.publish !== null && Predicate.isTupleOf(crate.publish, 1) && crate.publish[0] !== 'crates-io' ? crate.publish[0] : undefined;
                const registryFlags = registry === undefined ? [] : ['--registry', registry];
                const nx = { implicitDependencies: [], platforms: [], tags: [], targets: {}, ...crate.metadata?.nx };
                const benchmarks = crate.targets.flatMap((target) => (target.kind === 'bench' ? [{ name: target.name, profile: Option.getOrElse(decodeHarness(target.name), () => 'timing' as const) }] : []));
                const durable = benchmarks.some((row) => row.profile !== 'timing') || crate.dependencies.some((dep) => dep.name === 'criterion');
                const benchProfiles = Array.dedupe(benchmarks.map(Struct.get('profile')));
                const productFlags = [...(kinds.has('lib') ? ['--lib'] : []), ...(kinds.has('bin') ? ['--bins'] : [])];
                const docFlags = [...(crate.targets.some(({ kind, doc }) => kind === 'lib' && doc) ? ['--lib'] : []), ...(crate.targets.some(({ kind, doc }) => kind === 'bin' && doc) ? ['--bins'] : [])];
                const exampleTested = crate.targets.some(({ kind, test }) => kind === 'example' && test);
                const exampleBenched = crate.targets.some(({ kind, bench }) => kind === 'example' && bench);
                const hasBench = crate.targets.some(({ kind, bench }) => kind !== 'example' && bench);
                const testFlags = exampleTested ? crate.targets.flatMap((target) => (target.kind === 'test' && target.test ? ['--test', target.name] : [])) : Array.fromNullishOr(tested ? '--tests' : null);
                const benchFlags = exampleBenched ? crate.targets.flatMap((target) => (target.kind === 'bench' && target.bench ? ['--bench', target.name] : [])) : Array.fromNullishOr(hasBench ? '--benches' : null);
                const lintTargets = [...productFlags, ...testFlags, ...benchFlags];
                const releaseProfile = installable && 'dist' in profile ? 'dist' : 'release';
                const reached = new Set(graph.reach([root]));
                const linked = crates.filter((other) => other !== crate && reached.has(other.root));
                const selected = { ...shared, packages: { [name]: root }, ...(unification === 'selected' && { batchGroup: name }) };
                const dylintSelected = { ...selected, ...(Array.isReadonlyArrayNonEmpty(moduleFilesEnvPrefixes) && { moduleFilesEnvPrefixes }) };
                const bundle = Record.fromIterableWith([...linked, crate], (held) => [held.name, held.root]);
                const projectName = String.kebabToSnake(name);
                const doctested = crate.targets.some(Struct.get('doctest'));
                const nextested = nextest.length > 0 && tested;
                const mutated = crates.flatMap((other) => (crate.pathDependencies.includes(other.root) && other.versioned && !other.tested ? [other.name] : []));
                const mutation = (tested && Array.isReadonlyArrayNonEmpty(mutated) ? mutants : Option.none()).pipe(Option.map(({ input, output }) => ({ input, folder: Option.map(output, (at) => posix.join(at, projectName)) })));
                const snapshots = crate.dependencies.some((dep) => dep.name === 'insta') ? [...insta, ...['INSTA_UPDATE', 'INSTA_FORCE_UPDATE', 'INSTA_FORCE_PASS', 'INSTA_REQUIRE_FULL_MATCH', 'INSTA_GLOB_FILTER', 'INSTA_WORKSPACE_ROOT'].map((env) => ({ env }))] : [];
                const packable = versioned && crate.normalizable && linked.every((other) => other.normalizable && other.publish?.length !== 0);
                const packed = packable ? artifacts.map((artifact) => NxWorkspace.fileset(posix.join(artifact, 'package', `${name}-${version}.crate`))) : [];
                const selection = [...lintTargets, ...FEATURES, ...COMPILER_FLAGS];
                const developed = [...SOURCES, ...(built ? identity(root, 'development') : [])];
                const benchInputs = [...developed, ...config.overrides('run')];
                const benchOutputDir = context.resolveOutput(options.benchOutputPath ?? posix.join(targetDir, 'bench', '{projectName}'), root, projectName);
                const benched = { weight: context.cores, inputs: benchInputs, ...identified, options: { cwd, package: name, targets: benchmarks, outputDir: benchOutputDir }, configurations: Record.fromIterableWith(benchProfiles, (mode) => [mode, { profile: mode }]) };
                const benchRow = durable ? Plugin.bench(context, benched) : { verb: 'bench', target: cargoTarget('bench', { ...selected, commands: [{ args: Array.make('bench', '--locked', '--benches') }] }, { cache: false, parallelism: false, inputs: benchInputs }) };
                const nextestCmd = {
                    args: Array.make('nextest', 'run', '--locked', ...FEATURES, '--cargo-message-format', 'json-diagnostic-rendered-ansi', '--message-format', 'libtest-json-plus', '--message-format-version', '0.1'),
                    env: { NEXTEST_EXPERIMENTAL_LIBTEST_JSON: '1', NEXTEST_FAILURE_OUTPUT: 'never' },
                    expectTestSuites: true,
                };
                const doctest = { args: Array.make('test', '--doc', '--locked', '--no-fail-fast', ...FEATURES) };
                const testCommands = nextested ? Array.make(nextestCmd, ...(doctested ? [doctest] : [])) : Array.make(nextest.length > 0 ? doctest : { args: Array.make('test', '--locked', '--no-fail-fast', ...FEATURES) });
                const mutantsConfig = Option.match(mutation, {
                    onNone: () => ({}),
                    onSome: ({ folder }) => ({
                        mutants: {
                            packages: {},
                            commands: [{ args: Array.make('mutants', ...mutated.flatMap((held) => ['--package', held]), '--test-package', name, ...Option.match(folder, { onNone: Array.empty<string>, onSome: (at) => ['--output', at] })) }],
                            outputs: [
                                relativize(
                                    resolve(
                                        directory,
                                        Option.getOrElse(folder, () => '.'),
                                        'mutants.out',
                                    ),
                                ),
                            ]
                                .filter(NxWorkspace.isContained)
                                .map((at) => NxWorkspace.fileset(at)),
                        },
                    }),
                });
                const testInputs = [
                    ...developed,
                    ...config.overrides('run'),
                    ...(doctested ? config.overrides('rustdoc') : []),
                    ...snapshots,
                    ...mutation.pipe(Option.map(Struct.get('input')), Option.toArray),
                    ...(nextested ? [...nextest.map((at) => NxWorkspace.fileset(at)), { env: 'NEXTEST_PROFILE' }, { runtime: 'cargo nextest --version' }] : []),
                ];
                const sampling = crate.dependencies.some((dependency) => dependency.name === 'proptest') ? { sampling: { environment: 'PROPTEST_RNG_SEED' } } : {};
                const clippyConfig = Array.take(clippyConfigured ? clippyFixed.filter((file) => found.has(file)) : nearest(CONFIGS.clippy, root), 1).map((at) => NxWorkspace.fileset(at));
                const clippyInputs = [...clippyConfig, { env: 'CLIPPY_CONF_DIR' }];
                const lintSources = testFlags.length > 0 || benchFlags.length > 0 ? developed : SOURCES;
                const checkTools =
                    lintTargets.length === 0
                        ? []
                        : [
                              { technology: 'clippy', target: cargoTarget('clippy', { ...selected, commands: [{ args: Array.make('clippy', ...selection) }] }, { cache: true, inputs: [...lintSources, ...clippyInputs] }) },
                              ...(dylint ? [{ technology: 'dylint', target: cargoTarget('dylint', { ...dylintSelected, commands: [{ args: Array.make('dylint', '--all', '--fail-on-no-libraries'), passthroughArgs: selection }] }, { cache: true, inputs: [...lintSources, ...dylintInputs] }) }] : []),
                              ...(docFlags.length > 0 ? [{ technology: 'rustdoc', target: cargoTarget('doc', { ...selected, commands: [{ args: Array.make('doc', '--no-deps', ...docFlags, ...FEATURES, ...COMPILER_FLAGS) }] }, { cache: true, inputs: [...SOURCES, ...config.overrides('rustdoc')] }) }] : []),
                          ];
                const mergeCheck = checkTools.length > 1 || (sheared && root === cwd);
                const checkRows: readonly Plugin['TargetRow'][] = checkTools.map((row) => ({ verb: 'check', ...(mergeCheck && { merge: true }), ...row }));
                const fixCommands = Array.make({ args: Array.make('clippy', '--fix', '--allow-dirty', ...selection) }, ...(dylint ? [{ args: Array.make('dylint', '--all', '--fail-on-no-libraries', '--fix'), passthroughArgs: ['--allow-dirty', ...selection] }] : []));
                const fixRows: readonly Plugin['TargetRow'][] = lintTargets.length === 0 ? [] : [{ verb: 'fix', merge: sheared && root === cwd, target: cargoTarget('clippy --fix', { ...(dylint ? dylintSelected : selected), commands: fixCommands }, { inputs: [...lintSources, ...clippyInputs, ...dylintInputs] }) }];
                const baseDefault =
                    getNamedInputs(join(workspaceRoot, root), context)['default'] ??
                    (folders.includes(root) ? ['{projectRoot}/**/*', '!{projectRoot}/**/*.md'] : [posix.join('{projectRoot}', manifestName), ...folders.flatMap((folder) => [NxWorkspace.fileset(folder, '**/*'), `!${NxWorkspace.fileset(folder, '**/*.md')}`])]);
                const platformConstraint = nx.platforms.length > 0 ? { platforms: nx.platforms } : {};
                const packInputs = [...SOURCES, ...Array.dedupe([manifest, ...lockFiles, ...[crate, ...linked].flatMap(Struct.get('readmes'))]).map((at) => NxWorkspace.fileset(at))];
                const installRow = installable
                    ? (() => {
                          const installConfig = installConfigs.get(root) ?? config;
                          const installFiles = linked.flatMap((dep) =>
                              dep.folders.includes(dep.root) ? [NxWorkspace.fileset(dep.root, '**/*'), `!${NxWorkspace.fileset(dep.root, '**/*.md')}`] : [NxWorkspace.fileset(dep.manifestPath), ...dep.folders.flatMap((folder) => [NxWorkspace.fileset(folder, '**/*'), `!${NxWorkspace.fileset(folder, '**/*.md')}`])],
                          );
                          const installImplicit = nx.implicitDependencies.filter(Predicate.not(isForeignProject)).map((project) => ({ input: 'default', projects: [project] }));
                          const installInputs = [...baseDefault, ...installFiles, ...installImplicit, ...Array.dedupe([manifest, ...lockFiles, ...installConfig.files, ...toolchainConfig]).map((at) => NxWorkspace.fileset(at)), ...patched, { runtime: 'rustc -vV' }, ...installConfig.overrides('compile'), ...linker];
                          return [
                              {
                                  verb: 'install',
                                  target: cargoTarget(
                                      'install',
                                      { cwd, ...(installConfig.warningsDenied && { warnings: 'deny' as const }), commands: [{ args: Array.make('install', '--path', posix.relative(cwd, root) || '.', ...COMPILER_FLAGS, '--profile', releaseProfile) }] },
                                      { dependsOn: [], inputs: installInputs },
                                  ),
                              },
                          ];
                      })()
                    : [];
                const crateRows: readonly Plugin['TargetRow'][] = [
                    ...(benchmarks.length > 0 ? [benchRow] : []),
                    ...(products.length > 0
                        ? [
                              {
                                  verb: 'build',
                                  target: cargoTarget(
                                      'build',
                                      { ...selected, commands: [{ args: Array.make('build', ...FEATURES, ...COMPILER_FLAGS) }], outputs: produced('debug') },
                                      { ...(artifacts.length > 0 && { cache: true }), configurations: { release: { commands: [{ args: Array.make('build', ...COMPILER_FLAGS, '--profile', releaseProfile) }], outputs: produced(releaseProfile) } } },
                                  ),
                              },
                          ]
                        : []),
                    ...(tested || doctested ? [{ verb: 'test', ...sampling, target: cargoTarget(nextested ? 'nextest run' : 'test', { ...selected, commands: testCommands }, { cache: true, inputs: testInputs, configurations: mutantsConfig }) }] : []),
                    ...checkRows,
                    ...fixRows,
                    ...installRow,
                    ...(packed.length > 0 ? [{ verb: 'pack', release: true, target: cargoTarget('package', { cwd, packages: bundle, batchGroup: name, commands: [{ args: Array.make('package', '--no-verify', '--locked') }] }, { weight: 1, cache: true, inputs: packInputs, outputs: packed }) }] : []),
                ].map((row) => ({ ...platformConstraint, ...row }));
                const rows: readonly Plugin['TargetRow'][] = [...crateRows, ...(root === cwd ? workspaceTargets : [])];
                const defaultIdentity = Match.value({ built, targets: crate.targets, resolved }).pipe(
                    Match.when({ built: true }, () => identity(root, 'product')),
                    Match.when(
                        ({ targets }) => targets.length > 0,
                        () => identity(root, 'development'),
                    ),
                    Match.when({ resolved: true }, () => lockInputs.map((at) => NxWorkspace.fileset(at))),
                    Match.orElse(() => []),
                );
                const publishOpts = {
                    cwd,
                    commands: [Array.make('cargo', 'publish', '--package', name, ...registryFlags, '--locked')] as const,
                    preview: [Array.make('cargo', 'publish', ...Record.keys(bundle).flatMap((held) => ['--package', held]), ...registryFlags, '--dry-run', '--locked')] as const,
                    credentials: [registry === undefined ? 'CARGO_REGISTRY_TOKEN' : `CARGO_REGISTRIES_${String.kebabToSnake(registry).toUpperCase()}_TOKEN`],
                };
                const publishTargets = packable && crate.publish?.length !== 0 ? [{ ...platformConstraint, ...context.publish({ weight: 1, options: publishOpts, help: 'cargo publish --help' }) }] : [];
                const isModifier = (target: TargetConfiguration) => target.executor === undefined && target.command === undefined;
                const mergedTargets = new Set(rows.flatMap((row) => (row.merge === true && row.verb !== undefined ? [context.targetName(row.verb)] : [])));
                const appliedRows = rows.map((row) => {
                    const override = row.merge === true && row.verb !== undefined ? nx.targets[context.targetName(row.verb)] : undefined;
                    return override !== undefined && isModifier(override) ? { ...row, target: mergeTargetConfigurations(override, row.target) } : row;
                });
                const extraTargets = Record.toEntries(nx.targets)
                    .filter(([key, target]) => !mergedTargets.has(key) || !isModifier(target))
                    .map(([key, target]) => ({ name: key, target }));
                return [
                    root,
                    {
                        name: projectName,
                        metadata: { ...(nx.platforms.length > 0 && { platforms: nx.platforms }), ...Struct.pick(nx, ['host']) },
                        namedInputs: { default: [...baseDefault, ...workspaceNamedInputs, ...defaultIdentity] },
                        implicitDependencies: [...nx.implicitDependencies.filter(Predicate.not(isForeignProject)), ...Array.dedupe(Array.intersection(crate.pathDependencies, manifestRoots)).map(NxWorkspace.projectAt)],
                        ...(versioned && { release: { version: { versionActionsOptions: { workspace: manifest, ...(registry !== undefined && { registry }) } } } }),
                        ...(nx.tags.length > 0 && { tags: Array.dedupe(nx.tags) }),
                        clean: root === cwd ? clean : { cwd, commands: [['cargo', 'clean', '--package', name, '--locked']], parallelism: false, metadata: Struct.pick(clean.metadata, ['help']) },
                        targets: [...appliedRows, ...extraTargets, ...publishTargets],
                    },
                ];
            });

            const listingDirs = workspace?.members === undefined ? roots.map(escapeGlob) : [...(rootManifest.package === undefined ? [] : [escapeGlob(cwd)]), ...workspace.members.map((member) => posix.join(escapeGlob(cwd), member))];
            const staticSources = [manifest, posix.join(cwd, 'project.json'), posix.join(cwd, NxWorkspace.MANIFESTS[0]), ...crates.map(Struct.get('manifestPath')), ...lintFolders.map((folder) => posix.join(folder, manifestName)), ...NxWorkspace.ancestors(cwd).map((at) => posix.join(at, manifestName))].map(escapeGlob);
            const sources = Array.dedupe([...staticSources, ...(workspace?.members ?? []).map((pattern) => posix.join(escapeGlob(cwd), pattern, manifestName)), ...candidates]);
            const listings = Array.dedupe(listingDirs.map((dir) => posix.join(dir, '{src/main.rs,src/lib.rs,src/bin/*.rs,src/bin/*/main.rs,examples/*.rs,examples/*/main.rs,tests/*.rs,tests/*/main.rs,benches/*.rs,benches/*/main.rs,build.rs}')));
            const foreignEdges = crates.flatMap(({ root, metadata }) => (metadata?.nx?.implicitDependencies ?? []).flatMap((target) => (isForeignProject(target) ? [{ source: root, target, type: DependencyType.implicit } satisfies RawProjectGraphDependency] : [])));
            const installed = [...config.installed, ...(lockContained ? [] : [resolve(workspaceRoot, lockfile)])];
            const environment = Array.dedupe([...config.environment, ...installConfigs.values().flatMap(Struct.get('environment'))]);
            return { manifest, manifests, result: { projects: { ...(isProject(cwd) && !roots.includes(cwd) && { [cwd]: { clean, targets: workspaceTargets } }), ...projects }, edges: foreignEdges, sources, listings, installed, environment } };
        });

        const evaluations = yield* Cache.make({ capacity: normalizedAll.length, lookup: evaluateWorkspace });
        return Effect.fnUntraced(function* (at: string) {
            const file = NxWorkspace.normalizeRoot(at);
            const dir = NxWorkspace.normalizeRoot(posix.dirname(file));
            const own = decoded.get(file);
            const stated = own?.workspace === undefined ? own?.package?.workspace : '.';
            const enclosing = Array.findFirst(NxWorkspace.ancestors(dir), (folder) => Option.fromNullishOr(manifestsByRoot.get(folder)).pipe(Option.flatMap((held) => Option.map(Option.fromNullishOr(decoded.get(held)?.workspace), ({ exclude }) => ({ folder, held, exclude })))));
            const inherited = Option.filter(enclosing, ({ folder, exclude }) => !isExcluded(NxWorkspace.normalizeRoot(posix.relative(folder, dir)), globMatchers(exclude)));
            const owner = yield* Cache.get(evaluations, stated === undefined ? Option.match(inherited, { onNone: () => file, onSome: Struct.get('held') }) : NxWorkspace.normalizeRoot(posix.join(dir, stated, posix.basename(file))));
            const { manifest, result } = owner.manifests.includes(file) ? owner : yield* Cache.get(evaluations, file);
            return manifest === file ? result : { sources: [escapeGlob(file), escapeGlob(manifest)] };
        });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
