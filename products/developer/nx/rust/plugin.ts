import { realpathSync } from 'node:fs';
import { join, posix, resolve } from 'node:path';
import process from 'node:process';
import { DependencyType, escapeGlob, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { getNamedInputs, mergeTargetConfigurations } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Effect, Option, Order, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import { Toml } from 'effect/encoding';
import { CargoConfig } from '#/cargo-config';
import type { runCargo } from '#/executors/cargo/executor';
import type { resolveUnits } from '#/executors/resolve/executor';

// --- [VALUES] --------------------------------------------------------------------------

const COMPILER_FLAGS = ['--locked', '--keep-going', '--message-format', 'json-diagnostic-rendered-ansi'] as const;
const FEATURES = ['--all-features'] as const;
const MANIFEST = 'Cargo.toml';
const SOURCES = ['default', '^default'];
const CONFIGS = { toolchain: ['rust-toolchain.toml', 'rust-toolchain'], clippy: ['.clippy.toml', 'clippy.toml'], dylint: ['dylint.toml'], nextest: ['.config/nextest.toml'], mutants: ['.cargo/mutants.toml'], insta: ['.config/insta.yaml', 'insta.yaml', '.insta.yaml'] };
const INTERMEDIATES: readonly string[] = ['lib', 'rlib', 'proc-macro'];
const NAMED_KINDS: ReadonlySet<string> = new Set(['bin', 'example', 'test', 'bench', 'custom-build']);

// --- [TYPES] ---------------------------------------------------------------------------

type Inference = { readonly manifest: string; readonly manifests: readonly string[]; readonly result: Plugin['NodeResult'] };

const Strings = Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([])));
const Shear = { 'cargo-shear': Schema.optionalKey(Schema.Unknown) };
const NxTable = Schema.Struct({
    implicitDependencies: Strings,
    tags: Strings,
    platforms: Schema.Array(NxWorkspace.Platform).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    host: Schema.optionalKey(Schema.NonEmptyString),
    targets: Schema.Record(
        Schema.String,
        Schema.declare((row: unknown): row is TargetConfiguration => Predicate.isObject(row)),
    ).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
}).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})));
const Metadata = Schema.fromJsonString(
    Schema.Struct({
        workspace_root: Schema.String,
        target_directory: Schema.String,
        metadata: Schema.NullOr(Schema.Struct({ ...Shear, dylint: Schema.optionalKey(Schema.Struct({ libraries: Schema.Array(Schema.Union([Schema.Struct({ path: Schema.String }), Schema.Struct({ git: Schema.String, pattern: Schema.String })])) })) })),
        packages: Schema.Array(
            Schema.Struct({
                ...Struct.Record(['name', 'version', 'manifest_path'], Schema.String),
                publish: Schema.String.pipe(Schema.Array, Schema.NullOr),
                readme: Schema.NullOr(Schema.String),
                dependencies: Schema.Array(Schema.Struct({ ...Struct.Record(['name', 'req'], Schema.String), ...Struct.Record(['kind', 'source'], Schema.NullOr(Schema.String)), path: Schema.optionalKey(Schema.String) })),
                targets: Schema.Array(Schema.Struct({ kind: Schema.NonEmptyArray(Schema.String), crate_types: Schema.Array(Schema.String), ...Struct.Record(['name', 'src_path'], Schema.String), ...Struct.Record(['doc', 'doctest', 'test'], Schema.Boolean) })),
                metadata: Schema.Struct({ ...Shear, nx: NxTable }).pipe(Schema.NullOr),
            }),
        ),
    }),
);
const CargoManifest = Schema.Struct({
    package: Schema.optionalKey(Schema.Struct({ name: Schema.String, ...Struct.Record(['default-target', 'forced-target'], Schema.optionalKey(Schema.String)) })),
    profile: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)),
    patch: Schema.optionalKey(Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Struct({ path: Schema.optionalKey(Schema.String) })])))),
});
const Mutants = Schema.Struct({ output: Schema.optionalKey(Schema.String) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const isForeignProject = (entry: string) => !/^[\p{XID_Start}_][\p{XID_Continue}\-]*$/v.test(entry) && !/^!|[\(\)*:\[\{\|\}]/v.test(entry);
const filesIn = (folder: string) => [NxWorkspace.fileset(folder, '**/*'), `!${NxWorkspace.fileset(folder, '**/*.md')}`];
const sourcesOf = ({ root, manifestPath, folders }: { readonly root: string; readonly manifestPath: string; readonly folders: readonly string[] }) => (folders.includes(root) ? filesIn(root) : [NxWorkspace.fileset(manifestPath), ...folders.flatMap(filesIn)]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${MANIFEST}`,
    options: Schema.Struct({ benchOutputPath: Schema.optionalKey(Schema.NonEmptyString) }),
    technology: 'rust',
    versionActions: true,
    dependencies: true,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { workspaceRoot, configFiles, options, executor, nxExecutor, isProject, glob } = context;
        const { bench } = yield* Effect.promise(() => import('#/executors/bench/executor'));
        const decodeHarness = Schema.decodeUnknownOption(bench.Harness);
        const realRoot = realpathSync(workspaceRoot);
        const relativize = (at: string) => Option.getOrElse(Option.liftPredicate(NxWorkspace.relativize(realRoot, at), NxWorkspace.isContained), () => context.relativize(at));

        const inferWorkspace = Effect.fnUntraced(function* (file: string, described: string) {
            const { workspace_root, target_directory, metadata, packages } = yield* NxWorkspace.decode(Metadata, file)(described);
            const cwd = relativize(workspace_root);
            const manifest = posix.join(cwd, MANIFEST);
            const targetDir = relativize(target_directory);
            const crates = packages.map(({ manifest_path, metadata: stated, targets, dependencies, readme, ...pkg }) => {
                const manifestPath = relativize(manifest_path);
                const root = NxWorkspace.normalizeRoot(posix.dirname(manifestPath));
                const kinds = Array.groupBy(targets, ({ kind: [kind] }) => (NAMED_KINDS.has(kind) ? kind : 'lib'));
                return {
                    ...pkg,
                    manifestPath,
                    root,
                    kinds: (...names: readonly string[]) => names.flatMap((name) => kinds[name] ?? []),
                    nx: stated?.nx ?? { implicitDependencies: [], tags: [], platforms: [], targets: {} },
                    sheared: stated?.['cargo-shear'] !== undefined,
                    dependencies: new Set(dependencies.map(Struct.get('name'))),
                    linked: dependencies.flatMap(({ path }) => Array.fromNullishOr(path).map(relativize)),
                    normalizable: dependencies.every(({ kind, req, source }) => kind === 'dev' || req !== '*' || source?.startsWith('git+') === false),
                    versioned: pkg.version !== '0.0.0' || pkg.publish === null,
                    folders: Array.dedupe(targets.map(({ src_path }) => relativize(posix.dirname(NxWorkspace.normalizeRoot(src_path))))),
                    readmes: Array.fromNullishOr(readme)
                        .map((at) => posix.join(root, at))
                        .filter(NxWorkspace.isContained),
                };
            });
            const readFile = (at: string) => NxWorkspace.read(resolve(workspaceRoot, at));
            const [{ patch = {}, profile = {} }, config, installConfigs, packageTables] = yield* Effect.all(
                [
                    NxWorkspace.decodeFile(CargoManifest, manifest, { root: workspaceRoot, parse: Toml.parse }),
                    CargoConfig.load(workspaceRoot, cwd, readFile, context.env),
                    Effect.all(
                        Record.fromIterableWith(
                            crates.filter(({ kinds, versioned }) => versioned && kinds('bin').length > 0),
                            ({ root }) => [root, CargoConfig.load(workspaceRoot, cwd, readFile, context.env, root)] as const,
                        ),
                        { concurrency: 'unbounded' },
                    ),
                    Effect.all(
                        Record.fromIterableWith(crates, ({ root, manifestPath }) => [root, Effect.map(NxWorkspace.decodeFile(CargoManifest, manifestPath, { root: workspaceRoot, parse: Toml.parse }), Struct.get('package'))] as const),
                        { concurrency: 'unbounded' },
                    ),
                ],
                { concurrency: 'unbounded' },
            );
            const { lockfile, warningsDenied, unified } = config;
            const resolveDir = posix.join(targetDir, 'resolve');
            const roots = crates.map(Struct.get('root'));
            const manifests = Array.dedupe([manifest, ...crates.map(Struct.get('manifestPath'))]);
            const lockFiles = [lockfile].filter(NxWorkspace.isContained);
            const resolved = unified && NxWorkspace.isContained(targetDir) && lockFiles.length > 0 && (isProject(cwd) || roots.includes(cwd));
            const identity = (folder: string, features: 'product' | 'development') => (resolved ? [{ dependentTasksOutputFiles: posix.join(escapeGlob(resolveDir), escapeGlob(folder), features) }] : []);
            const libraries = metadata?.dylint?.libraries ?? [];
            const dylint = libraries.length > 0 && process.platform !== 'win32';
            const [lintFolders, gitLints] = Array.partition(dylint ? libraries : [], (row) => ('path' in row ? Result.succeed(NxWorkspace.normalizeRoot(posix.join(cwd, row.path))) : Result.fail(posix.basename(row.pattern))));
            const localLints = yield* Effect.forEach(
                lintFolders,
                (folder) =>
                    NxWorkspace.decodeFile(CargoManifest, posix.join(folder, MANIFEST), { root: workspaceRoot, parse: Toml.parse }).pipe(
                        Effect.map((held) => {
                            const name = held.package?.name ?? posix.basename(folder);
                            const projects = [context.readProjectName(folder, String.kebabToSnake(name))];
                            const inputs: NonNullable<TargetConfiguration['inputs']> = roots.includes(folder) ? [{ input: 'default', projects }, { input: 'default', projects, dependencies: true }, ...identity(folder, 'product')] : filesIn(folder);
                            return { name, inputs };
                        }),
                    ),
                { concurrency: 'unbounded' },
            );
            const moduleFilesEnvPrefixes = [...gitLints, ...localLints.map(Struct.get('name'))].map((name) => `${name.replaceAll('-', '_').toUpperCase()}_MODULE_FILES_`);
            const above = (folder: string, names: readonly string[]) => Array.cartesianWith(NxWorkspace.ancestorsOrSelf(folder), names, posix.join);
            const clippyFiles = (folder: string) => Option.match(config.clippyDir, { onNone: () => above(folder, CONFIGS.clippy), onSome: (at) => CONFIGS.clippy.map((name) => posix.join(at, name)).filter(NxWorkspace.isContained) });
            const candidates = Array.dedupe([
                ...config.candidates,
                ...Record.values(installConfigs).flatMap(Struct.get('candidates')),
                ...above(cwd, CONFIGS.toolchain),
                ...[...CONFIGS.dylint, ...CONFIGS.nextest, ...CONFIGS.mutants, ...CONFIGS.insta].map((name) => posix.join(cwd, name)),
                ...roots.flatMap(clippyFiles),
            ]).map(escapeGlob);
            const found = new Set((yield* glob(candidates)).flat());
            const first = (files: readonly string[]) =>
                Array.take(
                    files.filter((at) => found.has(at)),
                    1,
                );
            const rooted = (names: readonly string[]) => first(names.map((name) => posix.join(cwd, name)));
            const filesets = Array.map((at: string) => NxWorkspace.fileset(at));
            const toolchainFiles = first(above(cwd, CONFIGS.toolchain));
            const nextest = rooted(CONFIGS.nextest);
            const [mutants] = yield* Effect.forEach(rooted(CONFIGS.mutants), (at) => NxWorkspace.decodeFile(Mutants, at, { root: workspaceRoot, parse: Toml.parse }).pipe(Effect.map(({ output }) => ({ input: NxWorkspace.fileset(at), output }))));
            const graph = Reach(
                roots,
                crates.flatMap(({ root, linked }) => linked.map((path) => [root, path] as const)),
            );
            const sheared = metadata?.['cargo-shear'] !== undefined || crates.some(Struct.get('sheared'));
            const artifacts = [targetDir].filter(NxWorkspace.isContained);
            const identified = resolved ? { dependsOn: [{ projects: [NxWorkspace.projectAt(cwd)], target: context.targetName('resolve') }] } : {};
            const cargoTarget = (help: string, stated: (typeof runCargo)['options']['Encoded'], extra: Partial<TargetConfiguration> = {}): TargetConfiguration => ({
                executor: executor('cargo'),
                weight: context.cores,
                options: stated,
                inputs: SOURCES,
                metadata: { help: Plugin.help(`cargo ${help} --help`, '--verbose') },
                ...identified,
                ...extra,
            });
            const compiler = [{ runtime: 'rustc -vV' }, ...config.overrides('compile')];
            const linker = process.platform === 'linux' ? [{ runtime: 'cc -print-file-name=libc.so.6' }, { runtime: 'cc -print-file-name=libgcc_s.so.1' }] : [];
            const configs = filesets(Array.dedupe([...config.files, ...toolchainFiles]));
            const graphInputs = [...filesets([...manifests, ...lockFiles]), ...configs];
            const patched = Record.values(patch).flatMap((table) => Record.values(table).flatMap((row) => (Predicate.isObject(row) && row.path !== undefined ? [NxWorkspace.fileset(NxWorkspace.normalizeRoot(posix.join(cwd, row.path)), '**/*')] : [])));
            const lockInputs = filesets([...(unified ? manifests : [manifest]), ...lockFiles]);
            const shear = (fix: readonly string[]) => ({
                executor: nxExecutor('run'),
                options: { cwd, commands: [Array.make('cargo', 'shear', '--locked', '--deny-warnings', ...fix)] },
                inputs: [...graphInputs, ...roots.map((root) => NxWorkspace.fileset(root, '**/*.rs')), { runtime: 'cargo shear --version' }],
                metadata: { help: Plugin.help('cargo shear --help', '--expand') },
            });
            const dylintInputs = dylint ? [...localLints.flatMap(Struct.get('inputs')), ...filesets(rooted(CONFIGS.dylint)), { env: 'DYLINT_LIBRARY_PATH' }, { env: 'DYLINT_RUSTFLAGS' }, { runtime: 'cargo dylint --version' }] : [];
            const cleaning = (scope: readonly string[]) => ({ cwd, commands: [Array.make('cargo', 'clean', ...scope)], parallelism: false, metadata: { help: Plugin.help('cargo clean --help', '--dry-run') } });
            const upgrades = Array.map(Array.make(Array.make('cargo', 'upgrade', '--incompatible', 'allow', '--ignore-rust-version', '--recursive=false'), Array.make('cargo', 'update')), (apply) => ({ apply, preview: Array.append(apply, '--dry-run') }));
            const workspaceTargets: readonly Plugin['TargetRow'][] = [
                ...(sheared
                    ? [
                          { verb: 'check', merge: true, technology: 'cargo-shear', target: { cache: true, ...shear([]) } },
                          { verb: 'fix', merge: true, technology: 'cargo-shear', target: shear(['--fix']) },
                      ]
                    : []),
                ...(resolved
                    ? [
                          {
                              verb: 'resolve',
                              target: {
                                  executor: executor('resolve'),
                                  cache: true,
                                  inputs: [...graphInputs, ...patched, ...compiler],
                                  outputs: [NxWorkspace.fileset(resolveDir)],
                                  options: { cwd, outputDir: resolveDir } satisfies (typeof resolveUnits)['options']['Encoded'],
                                  metadata: { description: 'Digests what Cargo resolves for each crate, which keys its tasks in place of the lockfile', help: Plugin.help('cargo help build', '--unit-graph') },
                              },
                          },
                      ]
                    : []),
                context.upgrade({ options: { cwd, commands: Array.appendAll(libraries.length > 0 ? [{ apply: Array.make('cargo', 'dylint', 'upgrade', '--auto-correct') }] : [], upgrades) }, inputs: graphInputs, description: 'Upgrades Cargo dependency requirements and the lockfile', help: 'cargo upgrade --help' }),
            ];
            const projects = Record.fromIterableWith(crates, (crate): readonly [string, Plugin['ProjectDefinition']] => {
                const { name, root, version, versioned, publish, kinds, nx } = crate;
                const projectName = String.kebabToSnake(name);
                const [registry] = publish?.length === 1 ? publish.filter((stated) => stated !== 'crates-io') : [];
                const registryFlags = registry === undefined ? [] : ['--registry', registry];
                const products = kinds('lib', 'bin').filter((target) => Array.difference(target.crate_types, INTERMEDIATES).length > 0);
                const produced = (profileName: string) =>
                    Array.cartesian(artifacts, config.triples(packageTables[root])).flatMap(([artifact, triple]) => products.flatMap((product) => [product.name, `${product.name}.!(d)`, `lib${product.name}.!(d)`].map((output) => NxWorkspace.fileset(artifact, triple, profileName, output))));
                const flagsOf = (field: 'doc' | 'name') => [...(kinds('lib').some((target) => target[field]) ? ['--lib'] : []), ...(kinds('bin').some((target) => target[field]) ? ['--bins'] : [])];
                const tested = kinds('lib', 'bin', 'test', 'bench').some(Struct.get('test'));
                const doctested = kinds('lib').some(Struct.get('doctest'));
                const testFlags = kinds('example').some(Struct.get('test')) ? kinds('test').flatMap((target) => (target.test ? ['--test', target.name] : [])) : Array.fromNullishOr(tested ? '--tests' : null);
                const benchFlags = kinds('bench').length > 0 ? ['--benches'] : [];
                const productFlags = flagsOf('name');
                const docFlags = flagsOf('doc');
                const lintTargets = [...productFlags, ...testFlags, ...benchFlags];
                const benchmarks = kinds('bench').map((target) => ({ name: target.name, profile: Option.getOrElse(decodeHarness(target.name), () => 'timing' as const) }));
                const measured = benchmarks.some(({ profile: harness }) => harness !== 'timing') || crate.dependencies.has('criterion');
                const releaseProfile = versioned && kinds('bin').length > 0 && 'dist' in profile ? 'dist' : 'release';
                const reached = new Set(graph.reach([root]));
                const linked = crates.filter((other) => other !== crate && reached.has(other.root));
                const bundle = Record.fromIterableWith([...linked, crate], (held) => [held.name, held.root]);
                const selected = { cwd, ...(warningsDenied && { warnings: 'deny' as const }), packages: { [name]: root }, ...(!unified && { batchGroup: name }) };
                const linted = { ...selected, ...(moduleFilesEnvPrefixes.length > 0 && { moduleFilesEnvPrefixes }) };
                const mutated = crates.flatMap((other) => (tested && crate.linked.includes(other.root) && other.versioned && !other.kinds('lib', 'bin', 'test', 'bench').some(Struct.get('test')) ? ['--package', other.name] : []));
                const mutation = mutated.length > 0 ? mutants : undefined;
                const mutationOutput = mutation?.output === undefined ? [] : [posix.join(mutation.output, projectName)];
                const packable = versioned && crate.normalizable && linked.every((other) => other.normalizable && other.publish?.length !== 0);
                const selection = [...lintTargets, ...FEATURES, ...COMPILER_FLAGS];
                const developed = [...SOURCES, ...(kinds('lib', 'bin').length > 0 ? identity(root, 'development') : [])];
                const lintSources = testFlags.length + benchFlags.length > 0 ? developed : SOURCES;
                const benchInputs = [...developed, ...config.overrides('run')];
                const doctest = { args: Array.make('test', '--doc', '--locked', '--no-fail-fast', ...FEATURES) };
                const nextested = nextest.length > 0 && tested;
                const testCommands = nextested
                    ? Array.make(
                          {
                              args: Array.make('nextest', 'run', '--locked', ...FEATURES, '--cargo-message-format', 'json-diagnostic-rendered-ansi', '--message-format', 'libtest-json-plus', '--message-format-version', '0.1'),
                              env: { NEXTEST_EXPERIMENTAL_LIBTEST_JSON: '1', NEXTEST_FAILURE_OUTPUT: 'never' },
                              expectTestSuites: true,
                          },
                          ...(doctested ? [doctest] : []),
                      )
                    : Array.make(nextest.length > 0 ? doctest : { args: Array.make('test', '--locked', '--no-fail-fast', ...FEATURES) });
                const testInputs = [
                    ...benchInputs,
                    ...(doctested ? config.overrides('rustdoc') : []),
                    ...(crate.dependencies.has('insta') ? [...filesets(rooted(CONFIGS.insta)), ...['INSTA_UPDATE', 'INSTA_FORCE_UPDATE', 'INSTA_FORCE_PASS', 'INSTA_REQUIRE_FULL_MATCH', 'INSTA_GLOB_FILTER', 'INSTA_WORKSPACE_ROOT'].map((env) => ({ env }))] : []),
                    ...Array.fromNullishOr(mutation?.input),
                    ...(nextested ? [...filesets(nextest), { env: 'NEXTEST_PROFILE' }, { runtime: 'cargo nextest --version' }] : []),
                ];
                const clippyInputs = [...filesets(first(clippyFiles(root))), { env: 'CLIPPY_CONF_DIR' }];
                const checks = [
                    { technology: 'clippy', target: cargoTarget('clippy', { ...selected, commands: [{ args: Array.make('clippy', ...selection) }] }, { cache: true, inputs: [...lintSources, ...clippyInputs] }) },
                    ...(dylint ? [{ technology: 'dylint', target: cargoTarget('dylint', { ...linted, commands: [{ args: Array.make('dylint', '--all', '--fail-on-no-libraries'), passthroughArgs: selection }] }, { cache: true, inputs: [...lintSources, ...dylintInputs] }) }] : []),
                    ...(docFlags.length > 0 ? [{ technology: 'rustdoc', target: cargoTarget('doc', { ...selected, commands: [{ args: Array.make('doc', '--no-deps', ...docFlags, ...FEATURES, ...COMPILER_FLAGS) }] }, { cache: true, inputs: [...SOURCES, ...config.overrides('rustdoc')] }) }] : []),
                ];
                const joined = sheared && root === cwd;
                const fixes = Array.make({ args: Array.make('clippy', '--fix', '--allow-dirty', ...selection) }, ...(dylint ? [{ args: Array.make('dylint', '--all', '--fail-on-no-libraries', '--fix'), passthroughArgs: ['--allow-dirty', ...selection] }] : []));
                const lintRows: readonly Plugin['TargetRow'][] =
                    lintTargets.length === 0 ? [] : [...checks.map((row) => ({ verb: 'check', merge: joined || checks.length > 1, ...row })), { verb: 'fix', merge: joined, target: cargoTarget('clippy --fix', { ...linted, commands: fixes }, { inputs: [...lintSources, ...clippyInputs, ...dylintInputs] }) }];
                const baseDefault = getNamedInputs(join(workspaceRoot, root), context)['default'] ?? (crate.folders.includes(root) ? ['{projectRoot}/**/*', '!{projectRoot}/**/*.md'] : sourcesOf(crate));
                const implicit = nx.implicitDependencies.filter(Predicate.not(isForeignProject));
                const rows: readonly Plugin['TargetRow'][] = [
                    ...(benchmarks.length === 0
                        ? []
                        : [
                              measured
                                  ? Plugin.bench(context, {
                                        weight: context.cores,
                                        inputs: benchInputs,
                                        ...identified,
                                        options: { cwd, package: name, targets: benchmarks, outputDir: context.resolveOutput(options.benchOutputPath ?? posix.join(targetDir, 'bench', '{projectName}'), root, projectName) },
                                        configurations: Record.fromIterableWith(benchmarks, ({ profile: mode }) => [mode, { profile: mode }]),
                                    })
                                  : { verb: 'bench', target: cargoTarget('bench', { ...selected, commands: [{ args: Array.make('bench', '--locked', '--benches') }] }, { cache: false, parallelism: false, inputs: benchInputs }) },
                          ]),
                    ...(products.length === 0
                        ? []
                        : [
                              {
                                  verb: 'build',
                                  target: cargoTarget(
                                      'build',
                                      { ...selected, commands: [{ args: Array.make('build', ...FEATURES, ...COMPILER_FLAGS) }], outputs: produced('debug') },
                                      { cache: artifacts.length > 0, configurations: { release: { commands: [{ args: Array.make('build', ...COMPILER_FLAGS, '--profile', releaseProfile) }], outputs: produced(releaseProfile) } } },
                                  ),
                              },
                          ]),
                    ...(tested || doctested
                        ? [
                              {
                                  verb: 'test',
                                  ...(crate.dependencies.has('proptest') && { sampling: { environment: 'PROPTEST_RNG_SEED' } }),
                                  target: cargoTarget(
                                      nextested ? 'nextest run' : 'test',
                                      { ...selected, commands: testCommands },
                                      {
                                          cache: true,
                                          inputs: testInputs,
                                          ...(mutation !== undefined && {
                                              configurations: {
                                                  mutants: { packages: {}, commands: [{ args: Array.make('mutants', ...mutated, '--test-package', name, ...mutationOutput.flatMap((at) => ['--output', at])) }], outputs: filesets([posix.join(cwd, ...mutationOutput, 'mutants.out')].filter(NxWorkspace.isContained)) },
                                              },
                                          }),
                                      },
                                  ),
                              },
                          ]
                        : []),
                    ...lintRows,
                    ...Option.toArray(Record.get(installConfigs, root)).map((held) => ({
                        verb: 'install',
                        target: cargoTarget(
                            'install',
                            { cwd, ...(held.warningsDenied && { warnings: 'deny' as const }), commands: [{ args: Array.make('install', '--path', posix.relative(cwd, root) || '.', ...COMPILER_FLAGS, '--profile', releaseProfile) }] },
                            {
                                dependsOn: [],
                                inputs: [
                                    ...baseDefault,
                                    ...linked.flatMap(sourcesOf),
                                    ...implicit.map((project) => ({ input: 'default', projects: [project] })),
                                    ...filesets(Array.dedupe([manifest, ...lockFiles, ...held.files, ...toolchainFiles])),
                                    ...patched,
                                    { runtime: 'rustc -vV' },
                                    ...held.overrides('compile'),
                                    ...linker,
                                ],
                            },
                        ),
                    })),
                    ...(packable && artifacts.length > 0
                        ? [
                              {
                                  verb: 'pack',
                                  release: true,
                                  target: cargoTarget(
                                      'package',
                                      { cwd, packages: bundle, batchGroup: name, commands: [{ args: Array.make('package', '--no-verify', '--locked') }] },
                                      { weight: 1, cache: true, inputs: [...SOURCES, ...filesets(Array.dedupe([manifest, ...lockFiles, ...[crate, ...linked].flatMap(Struct.get('readmes'))]))], outputs: [NxWorkspace.fileset(posix.join(targetDir, 'package', `${name}-${version}.crate`))] },
                                  ),
                              },
                          ]
                        : []),
                    ...(packable && publish?.length !== 0
                        ? [
                              context.publish({
                                  weight: 1,
                                  options: {
                                      cwd,
                                      commands: [Array.make('cargo', 'publish', '--package', name, ...registryFlags, '--locked')],
                                      preview: [Array.make('cargo', 'publish', ...Record.keys(bundle).flatMap((held) => ['--package', held]), ...registryFlags, '--dry-run', '--locked')],
                                      credentials: [registry === undefined ? 'CARGO_REGISTRY_TOKEN' : `CARGO_REGISTRIES_${String.kebabToSnake(registry).toUpperCase()}_TOKEN`],
                                  },
                                  help: 'cargo publish --help',
                              }),
                          ]
                        : []),
                ].map((row) => ({ ...(nx.platforms.length > 0 && { platforms: nx.platforms }), ...row }));
                const modifiers = Record.filter(nx.targets, (target, key) => target.executor === undefined && target.command === undefined && rows.some(({ merge, verb }) => merge === true && verb !== undefined && context.targetName(verb) === key));
                const targets = [...rows, ...(root === cwd ? workspaceTargets : [])].map((row) =>
                    Option.match(row.merge === true && row.verb !== undefined ? Record.get(modifiers, context.targetName(row.verb)) : Option.none(), { onNone: () => row, onSome: (override) => ({ ...row, target: mergeTargetConfigurations(override, row.target) }) }),
                );
                return [
                    root,
                    {
                        name: projectName,
                        metadata: { ...(nx.platforms.length > 0 && { platforms: nx.platforms }), ...Struct.pick(nx, ['host']) },
                        namedInputs: { default: [...baseDefault, ...(resolved ? [] : lockInputs), ...configs, ...patched, ...compiler, ...linker, ...(crate.folders.length === 0 && resolved ? lockInputs : identity(root, kinds('lib', 'bin').length > 0 ? 'product' : 'development'))] },
                        implicitDependencies: [...implicit, ...Array.dedupe(crate.linked.filter((at) => roots.includes(at) || configFiles.includes(posix.join(at, MANIFEST)))).map(NxWorkspace.projectAt)],
                        ...(versioned && { release: { version: { versionActionsOptions: { workspace: manifest, ...(registry !== undefined && { registry }) } } } }),
                        ...(nx.tags.length > 0 && { tags: Array.dedupe(nx.tags) }),
                        clean: cleaning(root === cwd ? [] : ['--package', name, '--locked']),
                        targets: [...targets, ...Record.toEntries(nx.targets).flatMap(([key, target]) => (key in modifiers ? [] : [{ name: key, target }]))],
                    },
                ];
            });
            const lintManifests = lintFolders.map((folder) => posix.join(folder, MANIFEST));
            return {
                manifest,
                manifests,
                result: {
                    projects: { ...(isProject(cwd) && !roots.includes(cwd) && { [cwd]: { clean: cleaning([]), targets: workspaceTargets } }), ...projects },
                    edges: crates.flatMap(({ root, nx }) => nx.implicitDependencies.filter(isForeignProject).map((target) => ({ source: root, target, type: DependencyType.implicit }) satisfies RawProjectGraphDependency)),
                    sources: Array.dedupe([...[...manifests, ...lintManifests, posix.join(cwd, 'project.json'), posix.join(cwd, NxWorkspace.MANIFESTS[0])].map(escapeGlob), ...candidates]),
                    listings: [
                        posix.join(escapeGlob(cwd), '**', MANIFEST),
                        ...NxWorkspace.ancestors(cwd).map((at) => escapeGlob(posix.join(at, MANIFEST))),
                        ...roots.map((root) => posix.join(escapeGlob(root), '{src/main.rs,src/lib.rs,src/bin/*.rs,src/bin/*/main.rs,examples/*.rs,examples/*/main.rs,tests/*.rs,tests/*/main.rs,benches/*.rs,benches/*/main.rs,build.rs,README,README.md,README.txt}')),
                    ],
                    installed: [...config.installed, ...(lockFiles.length > 0 ? [] : [resolve(workspaceRoot, lockfile)])],
                    environment: Array.dedupe([config, ...Record.values(installConfigs)].flatMap(Struct.get('environment'))),
                },
            };
        });

        const owners = yield* Effect.reduce(
            Array.sortWith(missed, (file) => NxWorkspace.ancestors(file).length, Order.Number),
            () => new Map<string, Result.Result<Inference, Error>>(),
            (held, file) =>
                held.has(file)
                    ? Effect.succeed(held)
                    : run(['cargo', 'metadata', '--no-deps', '--format-version', '1', '--manifest-path', join(workspaceRoot, file)], { cwd: join(workspaceRoot, posix.dirname(file)) }).pipe(
                          Effect.asSome,
                          Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
                          Effect.flatMap((described) =>
                              Option.match(described, { onNone: () => Effect.succeed<Inference>({ manifest: file, manifests: missed, result: { warnings: [`no project from any ${MANIFEST}: no cargo on PATH`] } }), onSome: ({ stdout }) => Effect.map(inferWorkspace(file, stdout), (owner): Inference => owner) }),
                          ),
                          Effect.result,
                          Effect.map((owner) => new Map([...held, ...[file, ...Result.match(owner, { onFailure: Array.empty<string>, onSuccess: Struct.get('manifests') })].map((at) => [at, owner] as const)])),
                      ),
        );
        return (file: string) =>
            Effect.fromNullishOr(owners.get(file)).pipe(
                Effect.flatMap((owner) => Effect.fromResult(owner)),
                Effect.map(({ manifest, result }) => ({ ...(manifest === file ? result : { sources: [escapeGlob(file), escapeGlob(manifest)] }), executables: ['cargo'] })),
            );
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
