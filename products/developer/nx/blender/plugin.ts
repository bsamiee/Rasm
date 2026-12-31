import { posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { UvWorkspace } from '@rasm/nx-python/uv-workspace';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Number, Option, Order, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';
import { BlenderManifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const ARCHIVE_OUTPUTS = '**/[!.]*.zip';
const THREADS = { suite: 11, session: 2 } as const;

const RENDERED = { gpuBackend: 'auto', minDeltaRatio: 0.1, noiseFloorNs: 50_000, tailRatio: 0.2 } as const;
const BENCHMARKS = { gpu: { ...RENDERED, debugCycles: true, channels: ['gpu'] }, viewport: { ...RENDERED, mode: 'viewport', channels: ['gpu', 'display'] } } as const;

const SUITES = { test: 'tests', bench: 'benchmarks' } as const;
const PATTERNS = posix.join('**', `{${Struct.keys(SUITES).join(',')}}_*.py`);

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({
    artifactsPath: Schema.optionalKey(Schema.NonEmptyString),
    outputPath: Plugin.outputPath,
    wheelStore: Schema.optionalKey(Schema.NonEmptyString),
    credential: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('BLENDER_EXTENSIONS_TOKEN'))),
    testSupport: Schema.optionalKey(NxWorkspace.Root),
    testsRoot: NxWorkspace.Root.pipe(Schema.withDecodingDefaultKey(Effect.succeed('tests'))),
    storeUrl: BlenderManifest.extensionsPlatform,
    suites: Schema.Record(NxWorkspace.Root, NxWorkspace.Root).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const globIn = (dir: string, name: string) => posix.join(escapeGlob(dir), name);

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${BlenderManifest.file}`,
    options: Options,
    technology: 'blender',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { workspaceRoot, glob, namedInput, executor, nxExecutor, targetName, resolveOutput, publish, install, options } = context;
        const { testsRoot, testSupport, suites } = options;
        const suitesByManifest = Map.groupBy(Record.toEntries(suites), ([, manifest]) => manifest);
        const suiteDirs = (file: string) => {
            const dir = posix.dirname(file);
            const mirrored = NxWorkspace.isContained(posix.relative(testsRoot, dir)) ? [] : [posix.join(testsRoot, dir)];
            return testSupport === undefined ? [] : Array.dedupe([...mirrored, ...(suitesByManifest.get(file) ?? []).map(([entry]) => entry)]).filter((entry) => entry !== dir);
        };
        const suitesFor = Record.fromIterableWith(missed, (file) => [file, suiteDirs(file)]);
        const dirs = Array.dedupe([...missed.map(posix.dirname), ...Record.values(suitesFor).flat()]);
        const globs = [posix.join('**', UvWorkspace.lockFile), ...dirs.map((dir) => globIn(dir, PATTERNS))] as const;
        const [lockFiles = [], ...matches] = yield* glob(globs);
        const suiteFiles = new Map(Array.zip(dirs, matches));
        const lockRoots = Array.sortWith(
            lockFiles.map((file) => posix.dirname(file)),
            (root) => NxWorkspace.ancestors(root).length,
            Order.Number,
        );
        const workspaces = new Map(yield* Effect.forEach(lockRoots, (root) => Effect.map(UvWorkspace.read(context, root), (workspace) => [root, workspace] as const), { concurrency: 'unbounded' }));
        const lockInputs = (workspace: string) => [UvWorkspace.lockFile, UvWorkspace.manifest].map((file) => NxWorkspace.fileset(workspace, file));
        const owners = new Map([...workspaces].flatMap(([workspace, { members }]) => [{ root: workspace, name: undefined }, ...members].map(({ root, name }) => [root, { workspace, name }] as const)));
        const ownerOf = (dir: string) =>
            NxWorkspace.ancestorsOrSelf(dir)
                .values()
                .map((each) => owners.get(each)?.workspace)
                .find(Predicate.isNotUndefined);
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
            const dependencies = new Map<string, readonly string[]>();
            const local = (dir: string) => dependencies.getOrInsertComputed(dir, () => Array.fromNullishOr(ownerOf(dir) ?? owner).flatMap((workspace) => workspaces.get(workspace)?.localDependencies(dir) ?? []));
            const closure = local(root);
            const packs = closure.map((dir) => nameOf(dir, posix.basename(dir)));
            const lock = yield* BlenderManifest.readLock(workspaceRoot, owner);
            const supportedPlatforms = declared.requiredPlatforms(lock).platforms;
            const platforms = Array.dedupe(Array.getSomes(supportedPlatforms.map(NxWorkspace.platform)));
            const runningPlatforms = Option.match(
                Option.filter(BlenderManifest.runningPlatform, (running) => supportedPlatforms.includes(running)),
                { onNone: () => supportedPlatforms, onSome: Array.of },
            );
            const splitPack = runningPlatforms.length < supportedPlatforms.length;
            const extraSuites = suitesFor[file] ?? [];
            const used = Array.dedupe([...closure, ...extraSuites.flatMap(local), ...Array.fromNullishOr(testSupport).flatMap(local)]);
            const settings = new Map(
                yield* UvWorkspace.settings(
                    context,
                    used.map((dir) => posix.join(dir, UvWorkspace.manifest)),
                    file,
                ),
            );
            const packageAt = (dir: string) => settings.get(posix.join(dir, UvWorkspace.manifest));
            const { systems, here } = UvWorkspace.delivery(isProbe ? [] : closure.flatMap((dir) => packageAt(dir)?.platforms ?? []), supportedPlatforms);
            const outputPath = resolveOutput(options.outputPath, root, projectName);
            const archiveName = escapeGlob(`${declared.id}-${declared.version}`);
            const archives = (selected: readonly string[]) => ['', ...Array.match(selected, { onEmpty: () => ['-*'], onNonEmpty: Array.map((each) => `-${each.replaceAll('-', '_')}`) })].map((suffix) => globIn(outputPath, `${archiveName}${suffix}.zip`));
            const wheelStore = UndefinedOr.map(options.wheelStore, (path) => resolveOutput(path, root, projectName));
            const environments = (dir: string, name: string) => resolveOutput(posix.join(context.cacheRoot, 'blender', 'environments', '{projectName}'), dir, name);
            const suiteTargets = (dir: string, name: string, workspace: string) =>
                Array.fromNullishOr(testSupport).flatMap((support) => {
                    const suiteDeps = Array.dedupe([...local(dir), ...local(support)]).filter((dependency) => dependency !== dir && dependency !== support && dependency !== root);
                    const native = UvWorkspace.nativeBuilds(
                        Array.dedupe([...closure, ...suiteDeps]).flatMap((dependency) => packageAt(dependency)?.builds ?? []),
                        targetName('build'),
                    );
                    const suitePackage = owners.get(dir)?.name;
                    const inputs = ['default', { dependentTasksOutputFiles: native.length > 0 ? '**/*' : ARCHIVE_OUTPUTS }, ...[support, ...suiteDeps].flatMap(NxWorkspace.filesIn), ...lockInputs(workspace)];
                    const dependsOn = dir === root ? packTarget : { projects: [ownerRef], target: packTarget };
                    const target = { executor: executor('test-host'), dependsOn: [dependsOn, ...native], inputs };
                    return Struct.keys(SUITES)
                        .map((group) => ({ group, files: (suiteFiles.get(dir) ?? []).filter((each) => posix.basename(each).startsWith(`${group}_`)).length }))
                        .filter(({ files }) => files > 0)
                        .map(({ group, files }) => {
                            const sharedOptions = { manifest: file, workspace, testSupport: support, environmentPath: posix.join(environments(dir, name), group), ...(isProbe && { testDependencies: true }), ...Struct.pick(options, ['artifactsPath']), ...(suitePackage !== undefined && { suitePackage }) };
                            const description = `Runs Blender host ${SUITES[group]} against ${file} built by ${packTarget}`;
                            const sessions = Number.clamp(Math.trunc(Number.min(context.parallel, THREADS.suite) / THREADS.session), { minimum: 1, maximum: files });
                            return group === 'bench'
                                ? Plugin.bench(context, { ...target, options: { ...sharedOptions, mode: 'bench' }, configurations: BENCHMARKS, weight: context.cores, description })
                                : { verb: 'test-host', platforms, channels: ['gpu' as const], randomSeed: { flags: ['--hypothesis-seed', '--randomly-seed'] }, target: { ...target, options: { ...sharedOptions, sessions }, weight: sessions * THREADS.session, metadata: { description } } satisfies TargetConfiguration };
                        });
                });
            const hostMetadata = (targets: readonly Plugin['TargetRow'][]) => ({ metadata: { ...(Array.isReadonlyArrayNonEmpty(platforms) && { platforms }), ...(Array.isReadonlyArrayNonEmpty(targets) && { host: 'blender' }) } });
            const ownSuites = Array.fromNullishOr(owner).flatMap((workspace) => suiteTargets(root, projectName, workspace));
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
                                systems,
                                target: {
                                    executor: executor('pack'),
                                    cache: true,
                                    ...(closure.length > 0 && { dependsOn: [{ projects: closure.map(NxWorkspace.projectSelector), target: targetName('build') }] }),
                                    inputs: [{ dependentTasksOutputFiles: '**/*.whl' }, '{projectRoot}/**/*', ...Array.fromNullishOr(owner).flatMap(lockInputs), UvWorkspace.version, NxWorkspace.fileset('LICENSE')],
                                    options: { outputPath, outputs: archives(runningPlatforms), ...(wheelStore !== undefined && { wheelStore }), ...(owner !== undefined && { workspace: owner }), ...(splitPack && { platforms: runningPlatforms }), ...(builderIdentity !== undefined && { builderIdentity }) },
                                    ...(!isProbe && here.length > 0 && { configurations: { release: { platforms: here, outputs: archives(here) } } }),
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
                                return Array.fromNullishOr(ownerOf(dir) ?? owner).map((workspace) => ({ dir, suiteName, targets: suiteTargets(dir, suiteName, workspace) }));
                            })
                            .filter(({ targets }) => Array.isReadonlyArrayNonEmpty(targets)),
                        ({ dir, suiteName, targets }) => [dir, { name: suiteName, implicitDependencies: [ownerRef], ...hostMetadata(targets), clean: { cachePatterns: [escapeGlob(environments(dir, suiteName))] }, targets }],
                    ),
                },
                sources: Array.dedupe([...lockFiles.map((lockFile) => escapeGlob(lockFile)), ...[...owners.keys(), root, ...used, ...extraSuites].map((dir) => globIn(dir, UvWorkspace.manifest))]),
                listings: Array.dedupe([globs[0], ...[root, ...extraSuites].map((dir) => globIn(dir, PATTERNS))]),
                environment: ['UV_*'],
                executables: ['uv', 'blender_ext.py'],
            };
        });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
