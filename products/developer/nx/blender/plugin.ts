import { posix } from 'node:path';
import { arch, platform } from 'node:process';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { UvWorkspace } from '@rasm/nx-python/workspace';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Number, Option, Order, Record, Schema, Struct, UndefinedOr } from 'effect';
import { Toml } from 'effect/encoding';
import { Manifest } from '#/manifest';
import { Pyproject } from '#/pyproject';

// --- [VALUES] --------------------------------------------------------------------------

const ARCHIVE_OUTPUTS = '**/[!.]*.zip';
const HEADLESS_WEIGHT = 11;
const SUITES = {
    test: { verb: 'test-host', mode: 'headless', runs: 'tests', configurations: {}, ui: { ui: { mode: 'ui', channels: ['gpu', 'display'] } } },
    bench: { mode: 'bench', runs: 'benchmarks', configurations: { gpu: { gpuBackend: 'auto', debugCycles: true, channels: ['gpu'] } }, ui: { viewport: { mode: 'viewport', gpuBackend: 'auto', channels: ['gpu', 'display'] } } },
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
    storeUrl: Manifest.store,
    suites: Schema.Record(NxWorkspace.Root, Schema.Struct({ manifest: NxWorkspace.Root, ui: Schema.optionalKey(Schema.Boolean) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const located = (dir: string, name: string) => posix.join(escapeGlob(dir), name);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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
        const globs = ['**/uv.lock', ...Array.cartesianWith(dirs, [Pyproject.file, PATTERNS], located)] as const;
        const [lockFiles = [], ...matches] = yield* glob(globs);
        const found = new Map(Iterator.zip([globs.slice(1), matches]));
        const matched = (dir: string, name: string) => found.get(located(dir, name)) ?? [];
        const lockedFiles = Array.sortWith(
            lockFiles.map((file) => ({ root: posix.dirname(file), file })),
            ({ root }) => NxWorkspace.ancestors(root).length,
            Order.flip(Order.Number),
        );
        const decodedPyprojects = new Map(
            yield* Effect.forEach(
                Array.dedupe(dirs.flatMap((dir) => matched(dir, Pyproject.file))),
                (file) =>
                    NxWorkspace.decodeFile(Pyproject, file, { root: workspaceRoot, parse: Toml.parse }).pipe(
                        Effect.map((table) => [posix.dirname(file), table] as const),
                        Effect.orElseSucceed(() => [posix.dirname(file), undefined] as const),
                    ),
                { concurrency: 'unbounded' },
            ),
        );
        const workspaces = new Map(yield* Effect.forEach(lockedFiles, ({ root }) => Effect.map(UvWorkspace.read(context, root), (workspace) => [root, workspace] as const), { concurrency: 'unbounded' }));
        const locked = (workspace: string) => ['uv.lock', Pyproject.file].map((file) => NxWorkspace.fileset(workspace, file));
        const owners = new Map([...workspaces].toReversed().flatMap(([root, { members }]) => [root, ...members.map(Struct.get('root'))].map((dir) => [dir, root] as const)));
        const ownerOf = (dir: string) => NxWorkspace.ancestorsOrSelf(dir).flatMap((each) => Array.fromNullishOr(owners.get(each)))[0];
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
            const closure = owner === undefined ? [] : (workspaces.get(owner)?.localDependencies(root) ?? []);
            const lock = yield* UndefinedOr.match(owner, { onUndefined: () => Effect.undefined, onDefined: (at) => NxWorkspace.decodeFile(Manifest.Lock, posix.join(at, 'uv.lock'), { root: workspaceRoot, parse: Toml.parse }) });
            const { platforms: supported } = declared.locked(lock);
            const platforms = Array.dedupe(Array.getSomes(supported.map(NxWorkspace.platform)));
            const linuxSupported = platforms.length === 0 || platforms.includes('linux');
            const host = Option.getOrUndefined(Manifest.platform(`${platform}-${arch}`));
            const hostPlatforms = host !== undefined && supported.includes(host) ? [host] : supported;
            const splitPack = supported.length > 1 && hostPlatforms.length < supported.length;
            const source = input(root);
            const outputPath = resolveOutput(options.outputPath, root, projectName);
            const archives = (selected: readonly string[]) => ['', ...Array.match(selected, { onEmpty: () => ['-*'], onNonEmpty: Array.map((each) => `-${each.replaceAll('-', '_')}`) })].map((suffix) => located(outputPath, `${escapeGlob(`${declared.id}-${declared.version}`)}${suffix}.zip`));
            const wheelStore = UndefinedOr.map(options.wheelStore, (at) => resolveOutput(at, root, projectName));
            const environments = (dir: string, name: string) => resolveOutput(posix.join(context.cacheRoot, 'blender', 'environments', '{projectName}'), dir, name);
            const suiteTargets = ({ dir, name, workspace, dependsOn }: { readonly dir: string; readonly name: string; readonly workspace: string; readonly dependsOn: NonNullable<TargetConfiguration['dependsOn']> }) =>
                Array.fromNullishOr(testSupport).flatMap((support) => {
                    const suiteDeps = Array.dedupe([...(workspaces.get(workspace)?.localDependencies(dir) ?? []), ...(workspaces.get(workspace)?.localDependencies(support) ?? [])]).filter((at) => at !== dir && at !== support && at !== root);
                    return Struct.keys(SUITES)
                        .filter((group) => matched(dir, PATTERNS).some((each) => posix.basename(each).startsWith(`${group}_`)))
                        .map((group) => {
                            const { mode, runs, configurations, ui } = SUITES[group];
                            const suitePackage = ownerOf(dir) === workspace ? nameOf(dir) : undefined;
                            const sharedInputs = [
                                'default',
                                { dependentTasksOutputFiles: ARCHIVE_OUTPUTS },
                                NxWorkspace.fileset(support, '**/*'),
                                `!${NxWorkspace.fileset(support, '**', '*.md')}`,
                                ...suiteDeps.flatMap((at) => [NxWorkspace.fileset(at, '**', '*'), `!${NxWorkspace.fileset(at, '**', '*.md')}`]),
                                ...locked(workspace),
                            ];
                            const sharedOptions = { manifest: file, workspace, testSupport: support, environmentPath: posix.join(environments(dir, name), group), mode, ...(isProbe && { testDependencies: true }), ...Struct.pick(options, ['artifactsPath']), ...(suitePackage !== undefined && { suitePackage }) };
                            const sharedConfigs = { ...configurations, ...(suites[dir]?.manifest === file && suites[dir].ui === true && ui) };
                            const description = `Runs Blender host ${runs} against ${file} built by ${packTarget}`;
                            const target = { executor: executor('test-host'), dependsOn, inputs: sharedInputs, options: sharedOptions, configurations: sharedConfigs };
                            return group === 'bench'
                                ? Plugin.bench(context, { ...target, weight: context.cores, description })
                                : {
                                      verb: SUITES[group].verb,
                                      portable: mode === 'headless' && !('ui' in sharedConfigs) && linuxSupported,
                                      platforms,
                                      sampling: { flags: ['--hypothesis-seed', '--randomly-seed'] },
                                      target: { ...target, weight: Number.min(context.cores, HEADLESS_WEIGHT), cache: false, ...('ui' in sharedConfigs && { parallelism: false }), metadata: { description } } satisfies TargetConfiguration,
                                  };
                        });
                });
            const hosted = (targets: readonly { readonly verb?: string }[]) => ({ metadata: { ...(Array.isReadonlyArrayNonEmpty(platforms) && { platforms }), ...(Array.isReadonlyArrayNonEmpty(targets) && { host: 'blender' }) } });
            const ownSuites = Array.fromNullishOr(owner).flatMap((workspace) => suiteTargets({ dir: root, name: projectName, workspace, dependsOn: [packTarget] }));
            const extraSuites = suiteDirs(file);
            return {
                projects: {
                    [root]: {
                        name: projectName,
                        ...hosted(ownSuites),
                        clean: { patterns: [located(outputPath, `${escapeGlob(declared.id)}-*.zip`)], cachePatterns: Array.isReadonlyArrayNonEmpty(ownSuites) ? [escapeGlob(environments(root, projectName))] : [] },
                        ...(!isProbe && { release: { version: { versionActionsOptions: { storeUrl: options.storeUrl.href, ...(Array.isReadonlyArrayNonEmpty(supported) && { platforms: supported }) } } } }),
                        targets: [
                            {
                                verb: 'pack',
                                portable: !splitPack,
                                release: !isProbe,
                                target: {
                                    executor: executor('pack'),
                                    cache: true,
                                    ...(closure.length > 0 && { dependsOn: [{ projects: closure.map(NxWorkspace.projectAt), target: targetName('build') }] }),
                                    inputs: [{ dependentTasksOutputFiles: '**/*.whl' }, '{projectRoot}/**/*', ...Array.fromNullishOr(owner).flatMap(locked), { runtime: 'uv --color never --project . self version --short' }, NxWorkspace.fileset('LICENSE')],
                                    options: { outputPath, outputs: archives(hostPlatforms), ...(wheelStore !== undefined && { wheelStore }), ...(owner !== undefined && { workspace: owner }), ...(splitPack && { platforms: hostPlatforms }), ...(builderIdentity !== undefined && { builderIdentity }) },
                                    ...(!isProbe && splitPack && { configurations: { release: { platforms: supported, outputs: archives(supported) } } }),
                                    metadata: { description: `Packs ${file} archives through blender_ext.py build`, help: Plugin.help('blender_ext.py build --help') },
                                } satisfies TargetConfiguration,
                            },
                            {
                                verb: 'check',
                                portable: true,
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
                                return Array.fromNullishOr(ownerOf(dir) ?? owner).map((workspace) => ({ dir, suiteName, targets: suiteTargets({ dir, name: suiteName, workspace, dependsOn: [{ projects: [ownerRef], target: packTarget }] }) }));
                            })
                            .filter(({ targets }) => Array.isReadonlyArrayNonEmpty(targets)),
                        ({ dir, suiteName, targets }) => [dir, { name: suiteName, implicitDependencies: [ownerRef], ...hosted(targets), clean: { cachePatterns: [escapeGlob(environments(dir, suiteName))] }, targets }],
                    ),
                },
                sources: Array.dedupe([escapeGlob(file), ...lockedFiles.map((held) => escapeGlob(held.file)), ...[root, ...extraSuites].map((dir) => located(dir, Pyproject.file))]),
                listings: Array.dedupe([globs[0], ...[root, ...extraSuites].map((dir) => located(dir, PATTERNS))]),
                executables: ['uv', 'blender_ext.py'],
            };
        });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
