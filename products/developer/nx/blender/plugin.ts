import { posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Glob, Option, Order, Record, Schema, Struct } from 'effect';
import { Toml } from 'effect/encoding';
import { Manifest } from '#/manifest';
import { Pyproject } from '#/pyproject';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ARCHIVE_OUTPUTS = '**/[!.]*.zip';
const SUITES = {
    test: { verb: 'test-host', mode: 'headless', runs: 'tests', configurations: {}, ui: { ui: { mode: 'ui' } } },
    bench: { verb: 'bench', mode: 'bench', runs: 'benchmarks', configurations: { gpu: { gpuBackend: 'auto', debugCycles: true }, smoke: { smoke: true } }, ui: { viewport: { mode: 'viewport', gpuBackend: 'auto' } } },
} as const;
const PATTERNS = `{${Struct.keys(SUITES).join(',')}}_*.py`;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        artifactsPath: Schema.optionalKey(Schema.NonEmptyString),
        ...Plugin.benchOptions,
        outputPath: Plugin.outputPath,
        ...Record.map({ wheelStore: '.cache/blender/wheels', credential: 'BLENDER_EXTENSIONS_TOKEN' }, (fallback) => Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed(fallback)))),
        testSupport: Schema.optionalKey(NxWorkspace.Root),
        testsRoot: NxWorkspace.Root.pipe(Schema.withDecodingDefaultKey(Effect.succeed('tests'))),
        storeUrl: Manifest.store,
        suites: Schema.Record(NxWorkspace.Root, Schema.Struct({ manifest: NxWorkspace.Root, ui: Schema.optionalKey(Schema.Boolean) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const located = (dir: string, name: string) => posix.join(escapeGlob(dir), name);
const locked = (workspace: string) => ['uv.lock', Pyproject.file].map((name) => NxWorkspace.fileset(posix.join(workspace, name)));
const resolveWorkspaceGlob = (root: string, pattern: string) => {
    const segments = posix.normalize(posix.join(root, pattern)).split('/');
    const rootParts = root === '.' ? [] : root.split('/');
    const shared = Array.takeWhile(Array.zip(segments, rootParts), ([left, right]) => left === right).length;
    return Glob.make([...segments.slice(0, shared).map(Glob.escape), ...segments.slice(shared)].join('/'));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${Manifest.file}`,
    options: Options,
    technology: 'blender',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { workspaceRoot, glob, exec, input, executor, nxExecutor, targetName, resolveOutput, publish, install, options } = context;
        const { testsRoot, testSupport, suites } = options;
        const suiteDirs = (file: string) => {
            const dir = posix.dirname(file);
            const mirrored = NxWorkspace.isContained(posix.relative(testsRoot, dir)) ? [] : [posix.join(testsRoot, dir)];
            return testSupport === undefined ? [] : Array.dedupe([...mirrored, ...Record.keys(Record.filter(suites, ({ manifest }) => manifest === file))]).filter((entry) => entry !== dir);
        };
        const dirs = Array.dedupe([...missed.map((file) => posix.dirname(file)), ...missed.flatMap(suiteDirs)]);
        const globs = ['**/uv.lock', ...Array.cartesianWith(dirs, [Pyproject.file, PATTERNS], located)];
        const found = new Map(Iterator.zip([globs, yield* glob(globs)]));
        const matched = (dir: string, name: string) => found.get(located(dir, name)) ?? [];
        const roots = Array.sort(
            (found.get('**/uv.lock') ?? []).map((lock) => posix.dirname(lock)),
            Order.flip(Order.mapInput(Order.Number, (root: string) => NxWorkspace.ancestors(root).length)),
        );
        const pyprojectFiles = Array.dedupe([...roots.map((root) => posix.join(root, Pyproject.file)), ...dirs.flatMap((dir) => matched(dir, Pyproject.file))]);
        const decodedPyprojects = new Map(
            yield* Effect.forEach(
                pyprojectFiles,
                (file) =>
                    NxWorkspace.decodeFile(Pyproject, file, { root: workspaceRoot, parse: Toml.parse }).pipe(
                        Effect.map((table) => [posix.dirname(file), table] as const),
                        Effect.orElseSucceed(() => [posix.dirname(file), undefined] as const),
                    ),
                { concurrency: 'unbounded' },
            ),
        );
        const workspaces = roots.map((root) => {
            const ws = decodedPyprojects.get(root)?.tool?.uv?.workspace;
            return { root, members: (ws?.members ?? []).map((pattern) => resolveWorkspaceGlob(root, pattern)), exclude: (ws?.exclude ?? []).map((pattern) => resolveWorkspaceGlob(root, pattern)) };
        });
        const ownerOf = (dir: string) =>
            NxWorkspace.ancestorsOrSelf(dir).flatMap((each) =>
                Array.fromNullishOr(workspaces.find((workspace) => each === workspace.root || (workspace.members.some((pattern) => Glob.match(pattern, each)) && !workspace.exclude.some((pattern) => NxWorkspace.ancestorsOrSelf(each).some((at) => Glob.match(pattern, at)))))?.root),
            )[0];
        const nameOf = (dir: string) => decodedPyprojects.get(dir)?.project?.name;
        const builderIdentity = Option.getOrUndefined(Manifest.builderDigest());
        const packTarget = targetName('pack');
        return Effect.fnUntraced(function* (file: string) {
            const root = posix.dirname(file);
            const declared = yield* NxWorkspace.decodeFile(Manifest, file, { root: workspaceRoot, ...Manifest.decoding });
            const isProbe = NxWorkspace.isContained(posix.relative(testsRoot, root)) || Array.isReadonlyArrayNonEmpty(matched(root, PATTERNS));
            const projectName = nameOf(root) ?? declared.id;
            const owner = ownerOf(root);
            const ownerRef = NxWorkspace.projectAt(root);
            const lockFile = owner === undefined || !Array.isReadonlyArrayNonEmpty(matched(root, Pyproject.file)) ? undefined : posix.join(owner, 'uv.lock');
            const supported = declared.locked(lockFile === undefined ? undefined : yield* NxWorkspace.decodeFile(Manifest.Lock, lockFile, { root: workspaceRoot, parse: Toml.parse }));
            const platforms = Manifest.hosts(supported ?? []);
            const source = input(root);
            const outputPath = resolveOutput(options.outputPath, root, projectName);
            const suiteTargets = ({ dir, workspace, dependsOn, name }: { readonly dir: string; readonly workspace: string; readonly dependsOn: NonNullable<TargetConfiguration['dependsOn']>; readonly name: string }) =>
                Array.fromNullishOr(testSupport).flatMap((support) =>
                    Struct.keys(SUITES)
                        .filter((group) => matched(dir, PATTERNS).some((each) => posix.basename(each).startsWith(`${group}_`)))
                        .map((group) => {
                            const { verb, mode, runs, configurations, ui } = SUITES[group];
                            const suitePackage = ownerOf(dir) === workspace ? nameOf(dir) : undefined;
                            const sharedInputs = ['default', { dependentTasksOutputFiles: ARCHIVE_OUTPUTS }, NxWorkspace.fileset(support, '**/*'), ...locked(workspace)];
                            const sharedOptions = { manifest: file, workspace, testSupport: support, mode, ...(isProbe && { testDependencies: true }), ...Struct.pick(options, ['artifactsPath']), ...(suitePackage !== undefined && { suitePackage }) };
                            const sharedConfigs = { ...configurations, ...(suites[dir]?.manifest === file && suites[dir].ui === true && ui) };
                            const description = `Runs Blender host ${runs} against ${file} built by ${packTarget}`;
                            return group === 'bench'
                                ? Plugin.bench(context, { root: dir, name, executor: executor('test-host'), dependsOn, inputs: sharedInputs, options: sharedOptions, configurations: sharedConfigs, description })
                                : { verb, target: { executor: executor('test-host'), cache: false, parallelism: false, dependsOn, inputs: sharedInputs, options: sharedOptions, configurations: sharedConfigs, metadata: { description } } satisfies TargetConfiguration };
                        }),
                );
            const hosted = (targets: readonly { readonly verb?: string }[]) => ({ metadata: { ...(Array.isReadonlyArrayNonEmpty(platforms) && { platforms }), ...(Array.isReadonlyArrayNonEmpty(targets) && { host: 'blender' }) } });
            const ownSuites = Array.fromNullishOr(owner).flatMap((workspace) => suiteTargets({ dir: root, workspace, dependsOn: [packTarget], name: projectName }));
            const extraSuites = suiteDirs(file);
            const workspaceSources = owner === undefined ? roots.map((dir) => located(dir, Pyproject.file)) : [located(owner, 'uv.lock'), located(owner, Pyproject.file)];
            return {
                projects: {
                    [root]: {
                        name: projectName,
                        ...hosted(ownSuites),
                        ...(!isProbe && { release: { version: { versionActionsOptions: { storeUrl: options.storeUrl.href, ...(supported !== undefined && { platforms: supported }) } } } }),
                        targets: [
                            {
                                verb: 'pack',
                                release: !isProbe,
                                target: {
                                    executor: executor('pack'),
                                    cache: true,
                                    ...(nameOf(root) !== undefined && { dependsOn: [`^${targetName('build')}`] }),
                                    inputs: [{ dependentTasksOutputFiles: '**/*.whl', transitive: true }, source, `^${source}`, ...Array.fromNullishOr(owner).flatMap(locked), { runtime: 'uv --color never --project . self version --short' }, NxWorkspace.fileset('LICENSE'), { env: 'MACOSX_DEPLOYMENT_TARGET' }],
                                    outputs: [NxWorkspace.fileset(outputPath, '{options.platform ?? .}', '*.zip')],
                                    options: { outputPath, wheelStore: options.wheelStore, ...(owner !== undefined && { workspace: owner }), ...(builderIdentity !== undefined && { builderIdentity }) },
                                    metadata: { description: `Packs ${file} archives through blender_ext.py build`, help: Plugin.help('blender_ext.py build --help') },
                                } satisfies TargetConfiguration,
                            },
                            {
                                verb: 'check',
                                merge: true,
                                target: {
                                    executor: nxExecutor('run'),
                                    cache: true,
                                    options: { commands: [{ command: ['uv', ...Manifest.builder, 'validate', root], cwd: '.' }], parallel: true, ...(builderIdentity !== undefined && { builderIdentity }) },
                                    inputs: [source],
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
                                          help: `${exec()} nx run --help`,
                                      }),
                                  ]),
                        ],
                    },
                    ...Record.fromIterableWith(
                        extraSuites
                            .flatMap((dir) => {
                                const suiteName = nameOf(dir) ?? `${declared.id}-tests`;
                                return Array.fromNullishOr(ownerOf(dir) ?? owner).map((workspace) => ({ dir, suiteName, targets: suiteTargets({ dir, workspace, dependsOn: [{ projects: [ownerRef], target: packTarget }], name: suiteName }) }));
                            })
                            .filter(({ targets }) => Array.isReadonlyArrayNonEmpty(targets)),
                        ({ dir, suiteName, targets }) => [dir, { name: suiteName, implicitDependencies: [ownerRef], ...hosted(targets), targets }],
                    ),
                },
                sources: Array.dedupe([escapeGlob(file), ...workspaceSources, ...[root, ...extraSuites].map((dir) => located(dir, Pyproject.file))]),
                listings: Array.dedupe(['**/uv.lock', ...[root, ...extraSuites].map((dir) => located(dir, PATTERNS))]),
                executables: ['uv', 'blender_ext.py'],
            };
        });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
