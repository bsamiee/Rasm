import { posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { UvWorkspace } from '@rasm/nx-python/uv-workspace';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Number, Option, Order, Record, Schema, Struct, UndefinedOr } from 'effect';
import { BlenderManifest } from '#/manifest';
import { Pyproject } from '#/pyproject';

// --- [VALUES] --------------------------------------------------------------------------

const ARCHIVE_OUTPUTS = '**/[!.]*.zip';
const THREADS = { suite: 11, session: 2 } as const;
const RENDERED = { gpuBackend: 'auto', minDeltaRatio: 0.1, noiseFloorNs: 50_000, tailRatio: 0.2 } as const;
const SUITES = {
    test: { verb: 'test-host', mode: 'headless', runs: 'tests', configurations: {}, ui: { ui: { mode: 'ui', sessions: 1, channels: ['gpu', 'display'] } } },
    bench: { mode: 'bench', runs: 'benchmarks', configurations: { gpu: { ...RENDERED, debugCycles: true, channels: ['gpu'] } }, ui: { viewport: { ...RENDERED, mode: 'viewport', channels: ['gpu', 'display'] } } },
} as const;
const PATTERNS = `{${Struct.keys(SUITES).join(',')}}_*.py`;

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({
    artifactsPath: Schema.optionalKey(Schema.NonEmptyString),
    outputPath: Plugin.outputPath,
    wheelStore: Schema.optionalKey(Schema.NonEmptyString),
    credential: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('BLENDER_EXTENSIONS_TOKEN'))),
    testSupport: Schema.optionalKey(NxWorkspace.Root),
    testsRoot: NxWorkspace.Root.pipe(Schema.withDecodingDefaultKey(Effect.succeed('tests'))),
    storeUrl: BlenderManifest.extensionsPlatform,
    suites: Schema.Record(NxWorkspace.Root, Schema.Struct({ manifest: NxWorkspace.Root, ui: Schema.optionalKey(Schema.Boolean) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const globIn = (dir: string, name: string) => posix.join(escapeGlob(dir), name);
const systems = (targets: readonly string[]) => Array.dedupe(Array.getSomes(targets.map(NxWorkspace.platform)));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${BlenderManifest.file}`,
    options: Options,
    technology: 'blender',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { workspaceRoot, glob, namedInput, executor, nxExecutor, targetName, resolveOutput, publish, install, options } = context;
        const { testsRoot, testSupport, suites } = options;
        const suiteDirs = (file: string) => {
            const dir = posix.dirname(file);
            const mirrored = NxWorkspace.isContained(posix.relative(testsRoot, dir)) ? [] : [posix.join(testsRoot, dir)];
            return testSupport === undefined ? [] : Array.dedupe([...mirrored, ...Record.keys(Record.filter(suites, ({ manifest }) => manifest === file))]).filter((entry) => entry !== dir);
        };
        const dirs = Array.dedupe([...missed.map((file) => posix.dirname(file)), ...missed.flatMap(suiteDirs)]);
        const globs = [posix.join('**', BlenderManifest.lockFile), ...dirs.map((dir) => globIn(dir, PATTERNS))] as const;
        const [lockFiles = [], ...matches] = yield* glob(globs);
        const suiteFiles = new Map(Array.zip(dirs, matches));
        const lockRoots = Array.sortWith(
            lockFiles.map((file) => posix.dirname(file)),
            (root) => NxWorkspace.ancestors(root).length,
            Order.Number,
        );
        const workspaces = new Map(yield* Effect.forEach(lockRoots, (root) => Effect.map(UvWorkspace.read(context, root), (workspace) => [root, workspace] as const), { concurrency: 'unbounded' }));
        const lockInputs = (workspace: string) => [BlenderManifest.lockFile, Pyproject.file].map((file) => NxWorkspace.fileset(workspace, file));
        const owners = new Map([...workspaces].flatMap(([workspace, { members }]) => [{ root: workspace, name: undefined }, ...members].map(({ root, name }) => [root, { workspace, name }] as const)));
        const ownerOf = (dir: string) => NxWorkspace.ancestorsOrSelf(dir).flatMap((each) => Array.fromNullishOr(owners.get(each)))[0]?.workspace;
        const nameOf = (dir: string, fallback: string) => context.readProjectName(dir, owners.get(dir)?.name ?? fallback);
        const builderIdentity = Option.getOrUndefined(BlenderManifest.extensionCommandDigest());
        const packTarget = targetName('pack');
        return Effect.fnUntraced(function* (file: string) {
            const root = posix.dirname(file);
            const declared = yield* NxWorkspace.decodeFile(BlenderManifest, file, { root: workspaceRoot, ...BlenderManifest.decoding });
            const isProbe = NxWorkspace.isContained(posix.relative(testsRoot, root)) || Array.isReadonlyArrayNonEmpty(suiteFiles.get(root) ?? []);
            const projectName = nameOf(root, declared.id);
            const owner = ownerOf(root);
            const ownerRef = NxWorkspace.projectSelector(root);
            const closure = owner === undefined ? [] : (workspaces.get(owner)?.localDependencies(root) ?? []);
            const packs = closure.map((dir) => nameOf(dir, posix.basename(dir)));
            const lock = yield* BlenderManifest.readLock(workspaceRoot, owner);
            const supportedPlatforms = declared.requiredPlatforms(lock).platforms;
            const platforms = systems(supportedPlatforms);
            const runningPlatforms = Option.match(
                Option.filter(BlenderManifest.runningPlatform, (running) => supportedPlatforms.includes(running)),
                { onNone: () => supportedPlatforms, onSome: Array.of },
            );
            const splitPack = runningPlatforms.length < supportedPlatforms.length;
            const releasePack = !isProbe && splitPack;
            const wheels = releasePack && closure.length > 0 ? yield* UvWorkspace.wheelPlatforms(context, closure, file) : [];
            const releasePlatforms = systems(Array.intersection(supportedPlatforms, Array.getSomes(wheels.map(BlenderManifest.platform))));
            const outputPath = resolveOutput(options.outputPath, root, projectName);
            const archives = (selected: readonly string[]) => ['', ...Array.match(selected, { onEmpty: () => ['-*'], onNonEmpty: Array.map((each) => `-${each.replaceAll('-', '_')}`) })].map((suffix) => globIn(outputPath, `${escapeGlob(`${declared.id}-${declared.version}`)}${suffix}.zip`));
            const wheelStore = UndefinedOr.map(options.wheelStore, (path) => resolveOutput(path, root, projectName));
            const environments = (dir: string, name: string) => resolveOutput(posix.join(context.cacheRoot, 'blender', 'environments', '{projectName}'), dir, name);
            const suiteTargets = ({ dir, name, workspace, dependsOn }: { readonly dir: string; readonly name: string; readonly workspace: string; readonly dependsOn: NonNullable<TargetConfiguration['dependsOn']> }) =>
                Array.fromNullishOr(testSupport).flatMap((support) => {
                    const suiteDeps = Array.dedupe([...(workspaces.get(workspace)?.localDependencies(dir) ?? []), ...(workspaces.get(workspace)?.localDependencies(support) ?? [])]).filter((dependency) => dependency !== dir && dependency !== support && dependency !== root);
                    return Struct.keys(SUITES)
                        .map((group) => ({ group, files: (suiteFiles.get(dir) ?? []).filter((each) => posix.basename(each).startsWith(`${group}_`)).length }))
                        .filter(({ files }) => files > 0)
                        .map(({ group, files }) => {
                            const { mode, runs, configurations, ui } = SUITES[group];
                            const suitePackage = owners.get(dir)?.name;
                            const sharedInputs = ['default', { dependentTasksOutputFiles: ARCHIVE_OUTPUTS }, ...[support, ...suiteDeps].flatMap(NxWorkspace.filesIn), ...lockInputs(workspace)];
                            const sharedOptions = { manifest: file, workspace, testSupport: support, environmentPath: posix.join(environments(dir, name), group), mode, ...(isProbe && { testDependencies: true }), ...Struct.pick(options, ['artifactsPath']), ...(suitePackage !== undefined && { suitePackage }) };
                            const sharedConfigs = { ...configurations, ...(suites[dir]?.manifest === file && suites[dir].ui === true && ui) };
                            const description = `Runs Blender host ${runs} against ${file} built by ${packTarget}`;
                            const target = { executor: executor('test-host'), dependsOn, inputs: sharedInputs, options: sharedOptions, configurations: sharedConfigs };
                            const sessions = Number.clamp(Math.trunc(Number.min(context.parallel, THREADS.suite) / THREADS.session), { minimum: 1, maximum: files });
                            return group === 'bench'
                                ? Plugin.bench(context, { ...target, weight: context.cores, description })
                                : {
                                      verb: SUITES[group].verb,
                                      platforms,
                                      randomSeed: { flags: ['--hypothesis-seed', '--randomly-seed'] },
                                      target: { ...target, options: { ...sharedOptions, sessionThreads: THREADS.session }, weight: sessions * THREADS.session, ...('ui' in sharedConfigs && { parallelism: false }), metadata: { description } } satisfies TargetConfiguration,
                                  };
                        });
                });
            const hostMetadata = (targets: readonly { readonly verb?: string }[]) => ({ metadata: { ...(Array.isReadonlyArrayNonEmpty(platforms) && { platforms }), ...(Array.isReadonlyArrayNonEmpty(targets) && { host: 'blender' }) } });
            const ownSuites = Array.fromNullishOr(owner).flatMap((workspace) => suiteTargets({ dir: root, name: projectName, workspace, dependsOn: [packTarget] }));
            const extraSuites = suiteDirs(file);
            return {
                projects: {
                    [root]: {
                        name: projectName,
                        ...hostMetadata(ownSuites),
                        clean: { patterns: [globIn(outputPath, `${escapeGlob(declared.id)}-*.zip`)], cachePatterns: Array.isReadonlyArrayNonEmpty(ownSuites) ? [escapeGlob(environments(root, projectName))] : [] },
                        ...(packs.length > 0 && { implicitDependencies: packs }),
                        ...(!isProbe && { release: { version: { versionActionsOptions: { storeUrl: options.storeUrl.href, packs, ...(Array.isReadonlyArrayNonEmpty(supportedPlatforms) && { platforms: supportedPlatforms }) } } } }),
                        targets: [
                            {
                                verb: 'pack',
                                release: !isProbe,
                                ...(releasePlatforms.length > 0 && { configurations: { release: releasePlatforms } }),
                                target: {
                                    executor: executor('pack'),
                                    cache: true,
                                    ...(closure.length > 0 && { dependsOn: [{ projects: closure.map(NxWorkspace.projectSelector), target: targetName('build') }] }),
                                    inputs: [{ dependentTasksOutputFiles: '**/*.whl' }, '{projectRoot}/**/*', ...Array.fromNullishOr(owner).flatMap(lockInputs), { runtime: 'uv --color never --project . self version --short' }, NxWorkspace.fileset('LICENSE')],
                                    options: { outputPath, outputs: archives(runningPlatforms), ...(wheelStore !== undefined && { wheelStore }), ...(owner !== undefined && { workspace: owner }), ...(splitPack && { platforms: runningPlatforms }), ...(builderIdentity !== undefined && { builderIdentity }) },
                                    ...(releasePack && { configurations: { release: { platforms: supportedPlatforms, outputs: archives(supportedPlatforms) } } }),
                                    metadata: { description: `Packs ${file} archives through blender_ext.py build`, help: Plugin.help('blender_ext.py build --help') },
                                } satisfies TargetConfiguration,
                            },
                            {
                                verb: 'check',
                                merge: true,
                                target: {
                                    executor: nxExecutor('run'),
                                    cache: true,
                                    options: { commands: [{ command: ['uv', ...BlenderManifest.extensionCommand, 'validate', root], cwd: '.' }], ...(builderIdentity !== undefined && { builderIdentity }) },
                                    inputs: [namedInput(root)],
                                    metadata: { description: `Validates ${file} through blender_ext.py validate`, help: Plugin.help('blender_ext.py validate --help') },
                                } satisfies TargetConfiguration,
                            },
                            ...ownSuites,
                            ...(isProbe
                                ? []
                                : [
                                      install({ dependsOn: [packTarget], metadata: { description: 'Installs the built archive through blender --command extension install-file', help: Plugin.help('blender --command extension install-file --help') } }),
                                      publish({
                                          dependsOn: [packTarget],
                                          files: [ARCHIVE_OUTPUTS],
                                          options: {
                                              commands: [
                                                  [
                                                      'curl',
                                                      '--fail-with-body',
                                                      '-X',
                                                      'POST',
                                                      '--variable',
                                                      `%${options.credential}`,
                                                      '--expand-header',
                                                      `Authorization: bearer {{${options.credential}}}`,
                                                      '-F',
                                                      'version_file=@{args.file}',
                                                      new URL(`api/v1/extensions/${encodeURIComponent(declared.id)}/versions/upload/`, options.storeUrl).href,
                                                  ],
                                              ],
                                              credentials: [options.credential],
                                          },
                                          description: `Publishes packed ${declared.id} archives to ${options.storeUrl.href}`,
                                          help: 'curl --help all',
                                      }),
                                  ]),
                        ],
                    },
                    ...Record.fromIterableWith(
                        extraSuites
                            .flatMap((dir) => {
                                const suiteName = nameOf(dir, `${declared.id}-tests`);
                                return Array.fromNullishOr(ownerOf(dir) ?? owner).map((workspace) => ({ dir, suiteName, targets: suiteTargets({ dir, name: suiteName, workspace, dependsOn: [{ projects: [ownerRef], target: packTarget }] }) }));
                            })
                            .filter(({ targets }) => Array.isReadonlyArrayNonEmpty(targets)),
                        ({ dir, suiteName, targets }) => [dir, { name: suiteName, implicitDependencies: [ownerRef], ...hostMetadata(targets), clean: { cachePatterns: [escapeGlob(environments(dir, suiteName))] }, targets }],
                    ),
                },
                sources: Array.dedupe([...lockFiles.map((lockFile) => escapeGlob(lockFile)), ...[...owners.keys(), root, ...closure, ...extraSuites].map((dir) => globIn(dir, Pyproject.file))]),
                listings: Array.dedupe([globs[0], ...[root, ...extraSuites].map((dir) => globIn(dir, PATTERNS))]),
                environment: ['UV_*'],
                executables: ['uv', 'blender_ext.py'],
            };
        });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
