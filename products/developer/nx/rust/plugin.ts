import { existsSync, realpathSync } from 'node:fs';
import { join, posix } from 'node:path';
import process from 'node:process';
import { DependencyType, escapeGlob, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { getNamedInputs, mergeTargetConfigurations } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Effect, Option, Order, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import { Toml } from 'effect/encoding';
import { CargoConfig } from '#/cargo-config';
import type { cargoExecutor } from '#/executors/cargo/executor';
import type { installExecutor } from '#/executors/install/executor';
import type { resolveExecutor } from '#/executors/resolve/executor';

// --- [VALUES] --------------------------------------------------------------------------

const CARGO_FLAGS = ['--locked', '--keep-going', '--message-format', 'json-diagnostic-rendered-ansi'] as const;
const FEATURES = ['--all-features'] as const;
const MANIFEST = 'Cargo.toml';
const SOURCES = ['default', '^default'];
const CONFIGS = { toolchain: ['rust-toolchain.toml', 'rust-toolchain'], clippy: ['.clippy.toml', 'clippy.toml'], dylint: ['dylint.toml'], nextest: ['.config/nextest.toml'], mutants: ['.cargo/mutants.toml'], insta: ['.config/insta.yaml', 'insta.yaml', '.insta.yaml'] };
const DISCOVERED = `**/{${MANIFEST},src/main.rs,src/lib.rs,src/bin/*.rs,src/bin/*/main.rs,examples/*.rs,examples/*/main.rs,tests/*.rs,tests/*/main.rs,benches/*.rs,benches/*/main.rs,build.rs,README,README.md,README.txt}`;
const INTERMEDIATES: readonly string[] = ['lib', 'rlib', 'proc-macro'];
const NAMED_KINDS: ReadonlySet<string> = new Set(['bin', 'example', 'test', 'bench', 'custom-build']);

// --- [TYPES] ---------------------------------------------------------------------------

type Inference = { readonly manifest: string; readonly manifests: readonly string[]; readonly result: Plugin['NodeResult'] };

const Strings = NxWorkspace.listOf(Schema.String);
const Shear = { 'cargo-shear': Schema.optionalKey(Schema.Unknown) };
const NxTable = Schema.Struct({
    implicitDependencies: Strings,
    tags: Strings,
    platforms: NxWorkspace.listOf(NxWorkspace.Platform),
    host: Schema.optionalKey(Schema.NonEmptyString),
    releaseProfile: Schema.optionalKey(Schema.NonEmptyString),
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

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${MANIFEST}`,
    options: Schema.Struct({ benchmarkPath: Schema.optionalKey(Schema.NonEmptyString) }),
    technology: 'rust',
    versionActions: true,
    dependencies: true,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { workspaceRoot, configFiles, options, executor, nxExecutor, isProject } = context;
        const { benchExecutor } = yield* Effect.promise(() => import('#/executors/bench/executor'));
        const decodeProfile = Schema.decodeUnknownOption(benchExecutor.Profile);
        const realRoot = realpathSync(workspaceRoot);
        const relativize = (path: string) => Option.getOrElse(Option.liftPredicate(NxWorkspace.relativize(realRoot, path), NxWorkspace.isContained), () => context.relativize(path));

        const inferWorkspace = Effect.fnUntraced(function* (file: string, described: string) {
            const { workspace_root, target_directory, metadata, packages } = yield* NxWorkspace.decode(Metadata, file)(described);
            const cwd = relativize(workspace_root);
            const manifest = posix.join(cwd, MANIFEST);
            const targetDir = relativize(target_directory);
            const crates = packages.map(({ manifest_path, metadata: packageMetadata, targets, dependencies, readme, ...pkg }) => {
                const manifestPath = relativize(manifest_path);
                const root = NxWorkspace.normalizeRoot(posix.dirname(manifestPath));
                const grouped = Array.groupBy(targets, ({ kind: [kind] }) => (NAMED_KINDS.has(kind) ? kind : 'lib'));
                const targetsOf = (...names: readonly string[]) => names.flatMap((name) => grouped[name] ?? []);
                return {
                    ...pkg,
                    manifestPath,
                    root,
                    targetsOf,
                    artifactTargets: targetsOf('lib', 'bin').filter((target) => Array.difference(target.crate_types, INTERMEDIATES).length > 0),
                    nx: packageMetadata?.nx ?? { implicitDependencies: [], tags: [], platforms: [], targets: {} },
                    sheared: packageMetadata?.['cargo-shear'] !== undefined,
                    dependencies: new Set(dependencies.map(Struct.get('name'))),
                    pathDependencies: dependencies.flatMap(({ path }) => Array.fromNullishOr(path).map(relativize)),
                    normalizable: dependencies.every(({ kind, req, source }) => kind === 'dev' || req !== '*' || source?.startsWith('git+') === false),
                    versioned: pkg.version !== '0.0.0' || pkg.publish === null,
                    folders: Array.dedupe(targets.map(({ src_path }) => relativize(posix.dirname(NxWorkspace.normalizeRoot(src_path))))),
                    readmes: Array.fromNullishOr(readme)
                        .map((readmeFile) => posix.join(root, readmeFile))
                        .filter(NxWorkspace.isContained),
                };
            });
            const [{ patch = {}, profile = {} }, config, packageTables] = yield* Effect.all(
                [
                    NxWorkspace.decodeFile(CargoManifest, manifest, { root: workspaceRoot, parse: Toml.parse }),
                    CargoConfig.read(workspaceRoot, cwd),
                    Effect.all(
                        Record.fromIterableWith(
                            crates.filter(({ artifactTargets }) => artifactTargets.length > 0),
                            ({ root, manifestPath }) => [root, Effect.map(NxWorkspace.decodeFile(CargoManifest, manifestPath, { root: workspaceRoot, parse: Toml.parse }), Struct.get('package'))] as const,
                        ),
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
            const hasDigests = unified && NxWorkspace.isContained(targetDir) && lockFiles.length > 0 && (isProject(cwd) || roots.includes(cwd));
            const identity = (folder: string, features: 'product' | 'development') => (hasDigests ? [{ dependentTasksOutputFiles: posix.join(escapeGlob(resolveDir), escapeGlob(folder), features) }] : []);
            const libraries = metadata?.dylint?.libraries ?? [];
            const dylint = libraries.length > 0 && process.platform !== 'win32';
            const [libraryFolders, gitLibraries] = Array.partition(dylint ? libraries : [], (row) => ('path' in row ? Result.succeed(NxWorkspace.normalizeRoot(posix.join(cwd, row.path))) : Result.fail(posix.basename(row.pattern))));
            const localLibraries = yield* Effect.forEach(
                libraryFolders,
                (folder) =>
                    NxWorkspace.decodeFile(CargoManifest, posix.join(folder, MANIFEST), { root: workspaceRoot, parse: Toml.parse }).pipe(
                        Effect.map((libraryManifest) => {
                            const name = libraryManifest.package?.name ?? posix.basename(folder);
                            const projects = [context.readProjectName(folder, String.kebabToSnake(name))];
                            const inputs: NonNullable<TargetConfiguration['inputs']> = roots.includes(folder) ? [{ input: 'default', projects }, { input: 'default', projects, dependencies: true }, ...identity(folder, 'product')] : [...NxWorkspace.filesIn(folder)];
                            return { name, inputs };
                        }),
                    ),
                { concurrency: 'unbounded' },
            );
            const moduleFilesEnvPrefixes = [...gitLibraries, ...localLibraries.map(Struct.get('name'))].map((name) => `${name.replaceAll('-', '_').toUpperCase()}_MODULE_FILES_`);
            const above = (folder: string, names: readonly string[]) => Array.cartesianWith(NxWorkspace.ancestorsOrSelf(folder), names, posix.join);
            const clippyFiles = (folder: string) => Option.match(config.clippyConfDir, { onNone: () => above(folder, CONFIGS.clippy), onSome: (configFolder) => CONFIGS.clippy.map((name) => posix.join(configFolder, name)).filter(NxWorkspace.isContained) });
            const candidates = Array.dedupe([...above(cwd, CONFIGS.toolchain), ...[...CONFIGS.dylint, ...CONFIGS.nextest, ...CONFIGS.mutants, ...CONFIGS.insta].map((name) => posix.join(cwd, name)), ...roots.flatMap(clippyFiles)]);
            const existingFiles = new Set(candidates.filter((candidate) => existsSync(join(workspaceRoot, candidate))));
            const firstExisting = (files: readonly string[]) =>
                Array.take(
                    files.filter((candidate) => existingFiles.has(candidate)),
                    1,
                );
            const workspaceConfig = (names: readonly string[]) => firstExisting(names.map((name) => posix.join(cwd, name)));
            const filesets = Array.map((path: string) => NxWorkspace.fileset(path));
            const toolchainFiles = firstExisting(above(cwd, CONFIGS.toolchain));
            const nextest = workspaceConfig(CONFIGS.nextest);
            const [mutants] = yield* Effect.forEach(workspaceConfig(CONFIGS.mutants), (configFile) => NxWorkspace.decodeFile(Mutants, configFile, { root: workspaceRoot, parse: Toml.parse }).pipe(Effect.map(({ output }) => ({ input: NxWorkspace.fileset(configFile), output }))));
            const graph = Traversal(
                roots,
                crates.flatMap(({ root, pathDependencies }) => pathDependencies.map((path) => [root, path] as const)),
            );
            const sheared = metadata?.['cargo-shear'] !== undefined || crates.some(Struct.get('sheared'));
            const targetDirs = [targetDir].filter(NxWorkspace.isContained);
            const dependsOnDigest = hasDigests ? { dependsOn: [{ projects: [NxWorkspace.projectSelector(cwd)], target: context.targetName('resolve') }] } : {};
            const cargoTarget = (help: string, cargoOptions: (typeof cargoExecutor)['options']['Encoded'], extra: Partial<TargetConfiguration> = {}): TargetConfiguration => ({
                executor: executor('cargo'),
                weight: context.cores,
                options: cargoOptions,
                inputs: SOURCES,
                metadata: { help: Plugin.help(`cargo ${help} --help`, '--verbose') },
                ...dependsOnDigest,
                ...extra,
            });
            const compiler = [{ runtime: 'rustc -vV' }, ...config.overrides('compile')];
            const linker = process.platform === 'linux' ? [{ runtime: 'cc -print-file-name=libc.so.6' }, { runtime: 'cc -print-file-name=libgcc_s.so.1' }] : [];
            const configs = filesets(Array.dedupe([...config.files, ...toolchainFiles]));
            const graphInputs = [...filesets([...manifests, ...lockFiles]), ...configs];
            const patchInputs = Record.values(patch).flatMap((table) => Record.values(table).flatMap((row) => (Predicate.isObject(row) && row.path !== undefined ? [NxWorkspace.fileset(NxWorkspace.normalizeRoot(posix.join(cwd, row.path)), '**/*')] : [])));
            const lockInputs = filesets([...(unified ? manifests : [manifest]), ...lockFiles]);
            const shear = (fix: readonly string[]) => ({
                executor: nxExecutor('run'),
                options: { cwd, commands: [Array.make('cargo', 'shear', '--locked', '--deny-warnings', ...fix)] },
                inputs: [...graphInputs, ...roots.map((root) => NxWorkspace.fileset(root, '**/*.rs')), { runtime: 'cargo shear --version' }],
                metadata: { help: Plugin.help('cargo shear --help', '--expand') },
            });
            const dylintInputs = dylint ? [...localLibraries.flatMap(Struct.get('inputs')), ...filesets(workspaceConfig(CONFIGS.dylint)), { env: 'DYLINT_LIBRARY_PATH' }, { env: 'DYLINT_RUSTFLAGS' }, { runtime: 'cargo dylint --version' }] : [];
            const cleaning = (scope: readonly string[]) => ({ cwd, commands: [Array.make('cargo', 'clean', ...scope)], parallelism: false, metadata: { help: Plugin.help('cargo clean --help', '--dry-run') } });
            const upgrades = Array.map(Array.make(Array.make('cargo', 'upgrade', '--incompatible', 'allow', '--ignore-rust-version', '--recursive=false'), Array.make('cargo', 'update')), (apply) => ({ apply, preview: Array.append(apply, '--dry-run') }));
            const workspaceTargets: readonly Plugin['TargetRow'][] = [
                ...(sheared
                    ? [
                          { verb: 'check', merge: true, technology: 'cargo-shear', target: { cache: true, ...shear([]) } },
                          { verb: 'fix', merge: true, technology: 'cargo-shear', target: shear(['--fix']) },
                      ]
                    : []),
                ...(hasDigests
                    ? [
                          {
                              verb: 'resolve',
                              target: {
                                  executor: executor('resolve'),
                                  cache: true,
                                  inputs: [...graphInputs, ...patchInputs, ...compiler],
                                  outputs: [NxWorkspace.fileset(resolveDir)],
                                  options: { cwd, outputDir: resolveDir } satisfies (typeof resolveExecutor)['options']['Encoded'],
                                  metadata: { description: 'Digests what Cargo resolves for each crate, which keys its tasks in place of the lockfile', help: Plugin.help('cargo help build', '--unit-graph') },
                              },
                          },
                      ]
                    : []),
                context.upgrade({ options: { cwd, commands: Array.appendAll(libraries.length > 0 ? [{ apply: Array.make('cargo', 'dylint', 'upgrade', '--auto-correct') }] : [], upgrades) }, inputs: graphInputs, description: 'Upgrades Cargo dependency requirements and the lockfile', help: 'cargo upgrade --help' }),
            ];
            const projects = Record.fromIterableWith(crates, (crate): readonly [string, Plugin['ProjectDefinition']] => {
                const { name, root, version, versioned, publish, targetsOf, artifactTargets, nx } = crate;
                const projectName = String.kebabToSnake(name);
                const [registry] = publish?.length === 1 ? publish.filter((registryName) => registryName !== 'crates-io') : [];
                const registryFlags = registry === undefined ? [] : ['--registry', registry];
                const producedOutputs = (profileName: string) =>
                    Array.cartesian(targetDirs, config.triples(packageTables[root])).flatMap(([artifact, triple]) => artifactTargets.flatMap((product) => [product.name, `${product.name}.!(d)`, `lib${product.name}.!(d)`].map((output) => NxWorkspace.fileset(artifact, triple, profileName, output))));
                const flagsOf = (field: 'doc' | 'name') => [...(targetsOf('lib').some((target) => target[field]) ? ['--lib'] : []), ...(targetsOf('bin').some((target) => target[field]) ? ['--bins'] : [])];
                const hasTests = targetsOf('lib', 'bin', 'test', 'bench').some(Struct.get('test'));
                const hasDoctests = targetsOf('lib').some(Struct.get('doctest'));
                const testFlags = targetsOf('example').some(Struct.get('test')) ? targetsOf('test').flatMap((target) => (target.test ? ['--test', target.name] : [])) : Array.fromNullishOr(hasTests ? '--tests' : null);
                const benchFlags = targetsOf('bench').length > 0 ? ['--benches'] : [];
                const defaultTargetFlags = flagsOf('name');
                const docFlags = flagsOf('doc');
                const lintTargets = [...defaultTargetFlags, ...testFlags, ...benchFlags];
                const benchmarks = targetsOf('bench').map((target) => ({ name: target.name, profile: Option.getOrElse(decodeProfile(target.name), () => 'timing' as const) }));
                const usesHarness = benchmarks.some(({ profile: harness }) => harness !== 'timing') || crate.dependencies.has('criterion');
                const installable = versioned && targetsOf('bin').length > 0;
                const releaseProfile = nx.releaseProfile ?? (installable && 'dist' in profile ? 'dist' : 'release');
                const reachableRoots = new Set(graph.reachable([root]));
                const linkedCrates = crates.filter((other) => other !== crate && reachableRoots.has(other.root));
                const bundle = Record.fromIterableWith([...linkedCrates, crate], (member) => [member.name, member.root]);
                const selected = { cwd, ...(warningsDenied && { warnings: 'deny' as const }), packages: { [name]: root }, ...(!unified && { batchGroup: name }) };
                const mutatedPackages = crates.flatMap((other) => (hasTests && crate.pathDependencies.includes(other.root) && other.versioned && !other.targetsOf('lib', 'bin', 'test', 'bench').some(Struct.get('test')) ? ['--package', other.name] : []));
                const mutation = mutatedPackages.length > 0 ? mutants : undefined;
                const mutationOutput = mutation?.output === undefined ? [] : [posix.join(mutation.output, projectName)];
                const packable = versioned && crate.normalizable && linkedCrates.every((other) => other.normalizable && other.publish?.length !== 0);
                const selection = [...lintTargets, ...FEATURES, ...CARGO_FLAGS];
                const allTargetInputs = [...SOURCES, ...(targetsOf('lib', 'bin').length > 0 ? identity(root, 'development') : [])];
                const lintSources = testFlags.length + benchFlags.length > 0 ? allTargetInputs : SOURCES;
                const benchInputs = [...allTargetInputs, ...config.overrides('run')];
                const suiteInputs = [
                    ...benchInputs,
                    ...(crate.dependencies.has('insta') ? [...filesets(workspaceConfig(CONFIGS.insta)), ...['INSTA_UPDATE', 'INSTA_FORCE_UPDATE', 'INSTA_FORCE_PASS', 'INSTA_REQUIRE_FULL_MATCH', 'INSTA_GLOB_FILTER', 'INSTA_WORKSPACE_ROOT'].map((env) => ({ env }))] : []),
                    ...Array.fromNullishOr(mutation?.input),
                ];
                const mutating = mutation !== undefined && {
                    configurations: {
                        mutants: { packages: {}, commands: [{ args: Array.make('mutants', ...mutatedPackages, '--test-package', name, ...mutationOutput.flatMap((outputDir) => ['--output', outputDir])) }], outputs: filesets([posix.join(cwd, ...mutationOutput, 'mutants.out')].filter(NxWorkspace.isContained)) },
                    },
                };
                const usesNextest = nextest.length > 0 && hasTests;
                const suites = [
                    ...(usesNextest
                        ? [
                              {
                                  technology: 'nextest',
                                  target: cargoTarget(
                                      'nextest run',
                                      {
                                          ...selected,
                                          commands: [
                                              {
                                                  args: Array.make('nextest', 'run', '--locked', ...FEATURES, '--cargo-message-format', 'json-diagnostic-rendered-ansi', '--message-format', 'libtest-json-plus', '--message-format-version', '0.1'),
                                                  env: { NEXTEST_EXPERIMENTAL_LIBTEST_JSON: '1', NEXTEST_FAILURE_OUTPUT: 'never' },
                                                  partition: 'slice',
                                              },
                                          ],
                                      },
                                      { cache: true, inputs: [...suiteInputs, ...filesets(nextest), { env: 'NEXTEST_PROFILE' }, { runtime: 'cargo nextest --version' }], ...mutating },
                                  ),
                              },
                          ]
                        : []),
                    ...(hasDoctests || (hasTests && !usesNextest)
                        ? [
                              {
                                  technology: 'libtest',
                                  target: cargoTarget(
                                      'test',
                                      { ...selected, batchGroup: name, commands: [{ args: Array.make('test', ...(nextest.length > 0 ? ['--doc'] : []), '--locked', '--no-fail-fast', ...FEATURES) }] },
                                      { cache: true, inputs: [...suiteInputs, ...(hasDoctests ? config.overrides('rustdoc') : [])], ...(!usesNextest && mutating) },
                                  ),
                              },
                          ]
                        : []),
                ];
                const clippyInputs = [...filesets(firstExisting(clippyFiles(root))), { env: 'CLIPPY_CONF_DIR' }];
                const checks = [
                    { technology: 'clippy', target: cargoTarget('clippy', { ...selected, commands: [{ args: Array.make('clippy', ...selection) }] }, { cache: true, inputs: [...lintSources, ...clippyInputs] }) },
                    ...(dylint ? [{ technology: 'dylint', target: cargoTarget('dylint', { ...selected, commands: [{ args: Array.make('dylint', '--all', '--fail-on-no-libraries'), passthroughArgs: selection, moduleFilesEnvPrefixes }] }, { cache: true, inputs: [...lintSources, ...dylintInputs] }) }] : []),
                    ...(docFlags.length > 0 ? [{ technology: 'rustdoc', target: cargoTarget('doc', { ...selected, commands: [{ args: Array.make('doc', '--no-deps', ...docFlags, ...FEATURES, ...CARGO_FLAGS) }] }, { cache: true, inputs: [...SOURCES, ...config.overrides('rustdoc')] }) }] : []),
                ];
                const joinsWorkspace = sheared && root === cwd;
                const fixes = Array.make({ args: Array.make('clippy', '--fix', '--allow-dirty', ...selection) }, ...(dylint ? [{ args: Array.make('dylint', '--all', '--fail-on-no-libraries', '--fix'), passthroughArgs: ['--allow-dirty', ...selection], moduleFilesEnvPrefixes }] : []));
                const lintRows: readonly Plugin['TargetRow'][] =
                    lintTargets.length === 0
                        ? []
                        : [...checks.map((row) => ({ verb: 'check', merge: joinsWorkspace || checks.length > 1, ...row })), { verb: 'fix', merge: joinsWorkspace, target: cargoTarget('clippy --fix', { ...selected, commands: fixes }, { inputs: [...lintSources, ...clippyInputs, ...dylintInputs] }) }];
                const baseDefault = getNamedInputs(join(workspaceRoot, root), context)['default'] ?? (crate.folders.includes(root) ? ['{projectRoot}/**/*', '!{projectRoot}/**/*.md'] : [NxWorkspace.fileset(crate.manifestPath), ...crate.folders.flatMap(NxWorkspace.filesIn)]);
                const implicit = nx.implicitDependencies.filter(Predicate.not(isForeignProject));
                const rows: readonly Plugin['TargetRow'][] = [
                    ...(benchmarks.length === 0
                        ? []
                        : [
                              usesHarness
                                  ? Plugin.bench(context, {
                                        weight: context.cores,
                                        inputs: benchInputs,
                                        ...dependsOnDigest,
                                        options: { cwd, package: name, targets: benchmarks, outputPath: context.resolveOutput(options.benchmarkPath ?? posix.join(targetDir, 'bench', '{projectName}'), root, projectName) },
                                        configurations: Record.fromIterableWith(benchmarks, ({ profile: mode }) => [mode, { profile: mode }]),
                                    })
                                  : { verb: 'bench', target: cargoTarget('bench', { ...selected, commands: [{ args: Array.make('bench', '--locked', '--benches') }] }, { parallelism: false, inputs: benchInputs }) },
                          ]),
                    ...(artifactTargets.length === 0
                        ? []
                        : [
                              {
                                  verb: 'build',
                                  target: cargoTarget(
                                      'build',
                                      { ...selected, commands: [{ args: Array.make('build', ...FEATURES, ...CARGO_FLAGS) }], outputs: producedOutputs('debug') },
                                      { cache: targetDirs.length > 0, configurations: { release: { commands: [{ args: Array.make('build', ...CARGO_FLAGS, '--profile', releaseProfile) }], outputs: producedOutputs(releaseProfile) } } },
                                  ),
                              },
                          ]),
                    ...suites.map((row) => ({ verb: 'test', merge: suites.length > 1, ...(crate.dependencies.has('proptest') && { randomSeed: { environment: 'PROPTEST_RNG_SEED' } }), ...row })),
                    ...lintRows,
                    ...(installable
                        ? [
                              context.install({
                                  dependsOn: [{ target: context.targetName('build'), configuration: 'release' }],
                                  options: { cwd, programs: targetsOf('bin').map(Struct.get('name')) } satisfies (typeof installExecutor)['options']['Encoded'],
                                  metadata: { description: 'Copies the programs of its release build into bin of the Cargo install root' },
                              }),
                          ]
                        : []),
                    ...(packable && targetDirs.length > 0
                        ? [
                              {
                                  verb: 'pack',
                                  release: true,
                                  target: cargoTarget(
                                      'package',
                                      { cwd, packages: bundle, batchGroup: name, commands: [{ args: Array.make('package', '--no-verify', '--locked') }] },
                                      { weight: 1, cache: true, inputs: [...SOURCES, ...filesets(Array.dedupe([manifest, ...lockFiles, ...[crate, ...linkedCrates].flatMap(Struct.get('readmes'))]))], outputs: [NxWorkspace.fileset(posix.join(targetDir, 'package', `${name}-${version}.crate`))] },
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
                                      preview: [Array.make('cargo', 'publish', ...Record.keys(bundle).flatMap((packageName) => ['--package', packageName]), ...registryFlags, '--dry-run', '--locked')],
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
                        namedInputs: { default: [...baseDefault, ...(hasDigests ? [] : lockInputs), ...configs, ...patchInputs, ...compiler, ...linker, ...(crate.folders.length === 0 && hasDigests ? lockInputs : identity(root, targetsOf('lib', 'bin').length > 0 ? 'product' : 'development'))] },
                        implicitDependencies: [...implicit, ...Array.dedupe(crate.pathDependencies.filter((dependencyRoot) => roots.includes(dependencyRoot) || configFiles.includes(posix.join(dependencyRoot, MANIFEST)))).map(NxWorkspace.projectSelector)],
                        ...(versioned && { release: { version: { versionActionsOptions: { workspace: manifest, ...(registry !== undefined && { registry }) } } } }),
                        ...(nx.tags.length > 0 && { tags: Array.dedupe(nx.tags) }),
                        clean: cleaning(root === cwd ? [] : ['--package', name, '--locked']),
                        targets: [...targets, ...Record.toEntries(nx.targets).flatMap(([key, target]) => (key in modifiers ? [] : [{ name: key, target }]))],
                    },
                ];
            });
            const lintManifests = libraryFolders.map((folder) => posix.join(folder, MANIFEST));
            return {
                manifest,
                manifests,
                result: {
                    projects: { ...(isProject(cwd) && !roots.includes(cwd) && { [cwd]: { clean: cleaning([]), targets: workspaceTargets } }), ...projects },
                    edges: crates.flatMap(({ root, nx }) => nx.implicitDependencies.filter(isForeignProject).map((target) => ({ source: root, target, type: DependencyType.implicit }) satisfies RawProjectGraphDependency)),
                    folders: [cwd],
                    sources: Array.dedupe([...manifests, ...lintManifests, ...config.candidates, ...candidates]).map(escapeGlob),
                    listings: [DISCOVERED],
                    installed: config.installed,
                    environment: config.environment,
                },
            };
        });

        const owners = yield* Effect.reduce(
            Array.sortWith(missed, (file) => NxWorkspace.ancestors(file).length, Order.Number),
            () => new Map<string, Result.Result<Inference, Error>>(),
            (ownersByManifest, file) =>
                ownersByManifest.has(file)
                    ? Effect.succeed(ownersByManifest)
                    : runProcess(['cargo', 'metadata', '--no-deps', '--format-version', '1'], { cwd: join(workspaceRoot, posix.dirname(file)) }).pipe(
                          Effect.asSome,
                          Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
                          Effect.flatMap((described) =>
                              Option.match(described, { onNone: () => Effect.succeed<Inference>({ manifest: file, manifests: missed, result: { warnings: [`no project from any ${MANIFEST}: no cargo on PATH`] } }), onSome: ({ stdout }) => Effect.map(inferWorkspace(file, stdout), (owner): Inference => owner) }),
                          ),
                          Effect.result,
                          Effect.map((owner) => new Map([...ownersByManifest, ...[file, ...Result.match(owner, { onFailure: Array.empty<string>, onSuccess: Struct.get('manifests') })].map((manifestFile) => [manifestFile, owner] as const)])),
                      ),
        );
        return (file: string) =>
            Effect.fromNullishOr(owners.get(file)).pipe(
                Effect.flatMap((owner) => Effect.fromResult(owner)),
                Effect.map(({ manifest, result: { environment = [], ...result } }) => ({ ...(manifest === file ? result : { sources: [escapeGlob(manifest)] }), environment: ['RUSTUP_*', ...environment], executables: ['cargo'] })),
            );
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
