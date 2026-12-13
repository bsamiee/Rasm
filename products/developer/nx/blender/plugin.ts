import { join, posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Order, Predicate, Record, Schema, String, Struct } from 'effect';
import { Toml } from 'effect/encoding';
import { Manifest } from '#/manifest';
import { Pyproject } from '#/pyproject';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ARCHIVE_OUTPUTS = '**/[!.]*.zip';
const SUITES = {
    test: { verb: 'test-host', mode: 'headless', runs: 'tests', configurations: {}, ui: { ui: { mode: 'ui' } } },
    bench: {
        verb: 'bench',
        mode: 'bench',
        runs: 'benchmarks',
        configurations: { update: { updateBaseline: true }, gpu: { gpuBackend: 'auto', debugCycles: true }, smoke: { smoke: true } },
        ui: { viewport: { mode: 'viewport', gpuBackend: 'auto' } },
    },
} as const;
const PATTERNS = `{${Struct.keys(SUITES).join(',')}}_*.py`;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        ...Struct.Record(['artifactsPath', 'baselinesPath', 'ledgerPath'], Schema.optionalKey(Schema.NonEmptyString)),
        ...Record.map({ outputPath: '{projectRoot}', wheelStore: '.cache/blender/wheels', credential: 'BLENDER_EXTENSIONS_TOKEN' }, (fallback) => Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed(fallback)))),
        testSupport: Schema.optionalKey(NxWorkspace.Root),
        testsRoot: NxWorkspace.Root.pipe(Schema.withDecodingDefaultKey(Effect.succeed('tests'))),
        storeUrl: Manifest.store,
        suites: Schema.Record(NxWorkspace.Root, Schema.Struct({ manifest: NxWorkspace.Root, ui: Schema.optionalKey(Schema.Boolean) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const located = (dir: string, name: string) => posix.join(escapeGlob(dir), name);
const locked = (workspace: string) => ['uv.lock', Pyproject.file].map((name) => NxWorkspace.fileset(posix.join(workspace, name)));
const help = (verb: string) => Plugin.help(`uv ${Manifest.builder.map(quoteShellArg).join(' ')} ${verb} --help`);

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${Manifest.file}`,
    options: Options,
    technology: 'blender',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { run } = yield* Effect.promise(() => import('@rasm/process/child/run'));
        const { workspaceRoot, glob, relativize, exec, input, executor, nxExecutor, targetName, resolveOutput, publish, install, options } = context;
        const { testsRoot, testSupport, suites } = options;
        const suiteDirs = (file: string) => (testSupport === undefined ? [] : Array.dedupe([posix.join(testsRoot, posix.dirname(file)), ...Record.keys(Record.filter(suites, ({ manifest }) => manifest === file))]).filter((dir) => dir !== posix.dirname(file)));
        const dirs = Array.dedupe([...missed.map((file) => posix.dirname(file)), ...missed.flatMap(suiteDirs)]);
        const globs = ['**/uv.lock', ...Array.cartesianWith(dirs, [Pyproject.file, PATTERNS], located)];
        const found = new Map(Iterator.zip([globs, yield* glob(globs)]));
        const matched = (dir: string, name: string) => found.get(located(dir, name)) ?? [];
        const roots = Array.sort(
            (found.get('**/uv.lock') ?? []).map((lock) => posix.dirname(lock)),
            Order.mapInput(Order.Number, (root: string) => NxWorkspace.ancestors(root).length),
        );
        const [listed, declaredNames] = yield* Effect.all(
            [
                Effect.forEach(
                    roots,
                    (root) =>
                        Effect.map(run(['uv', '--color', 'never', 'workspace', 'list', '--project', '.', '--paths'], { cwd: join(workspaceRoot, root) }), ({ stdout }) =>
                            Iterator.from(String.linesIterator(stdout))
                                .filter(String.isNonEmpty)
                                .map((member) => [relativize(member), root] as const)
                                .toArray(),
                        ),
                    { concurrency: 'unbounded' },
                ),
                Effect.forEach(
                    dirs.flatMap((dir) => matched(dir, Pyproject.file)),
                    (file) =>
                        NxWorkspace.decodeFile(Pyproject.schema, file, { root: workspaceRoot }).pipe(
                            Effect.map(({ project }) => [posix.dirname(file), project?.name] as const),
                            Effect.orElseSucceed(() => [posix.dirname(file), undefined] as const),
                        ),
                    { concurrency: 'unbounded' },
                ),
            ],
            { concurrency: 'unbounded' },
        );
        const members = new Map(listed.flat());
        const names = new Map(declaredNames);
        const ownerOf = (dir: string) =>
            NxWorkspace.ancestorsOrSelf(dir)
                .map((each) => members.get(each) ?? (roots.includes(each) ? each : undefined))
                .find(Predicate.isNotUndefined);
        const packTarget = targetName('pack');
        return Effect.fnUntraced(function* (file: string) {
            const root = posix.dirname(file);
            const declared = yield* NxWorkspace.decodeFile(Manifest, file, { root: workspaceRoot, ...Manifest.decoding });
            const isProbe = NxWorkspace.isContained(posix.relative(testsRoot, root)) || Array.isReadonlyArrayNonEmpty(matched(root, PATTERNS));
            const projectName = names.get(root) ?? declared.id;
            const owner = ownerOf(root);
            const ownerRef = NxWorkspace.projectAt(root);
            const lockFile = owner === undefined || !Array.isReadonlyArrayNonEmpty(matched(root, Pyproject.file)) ? undefined : posix.join(owner, 'uv.lock');
            const supported = declared.locked(lockFile === undefined ? undefined : yield* NxWorkspace.decodeFile(Manifest.Lock, lockFile, { root: workspaceRoot, parse: Toml.parse }));
            const platforms = Manifest.hosts(supported ?? []);
            const source = input(root);
            const inputs = [source, `^${source}`, ...Array.fromNullishOr(owner).flatMap(locked), { runtime: 'uv --color never --project . self version --short' }, { runtime: Manifest.runtime }];
            const outputPath = resolveOutput(options.outputPath, root, projectName);
            const suiteTargets = ({ dir, workspace, dependsOn, name }: { readonly dir: string; readonly workspace: string; readonly dependsOn: NonNullable<TargetConfiguration['dependsOn']>; readonly name: string }) =>
                Array.fromNullishOr(testSupport).flatMap((support) =>
                    Struct.keys(SUITES)
                        .filter((group) => matched(dir, PATTERNS).some((each) => posix.basename(each).startsWith(`${group}_`)))
                        .map((group) => {
                            const { verb, mode, runs, configurations, ui } = SUITES[group];
                            const suitePackage = members.get(dir) === workspace ? names.get(dir) : undefined;
                            return {
                                verb,
                                target: {
                                    executor: executor('test-host'),
                                    cache: false,
                                    parallelism: false,
                                    dependsOn,
                                    inputs: ['default', { dependentTasksOutputFiles: ARCHIVE_OUTPUTS }, NxWorkspace.fileset(support, '**/*'), ...locked(workspace)],
                                    options: {
                                        manifest: file,
                                        workspace,
                                        testSupport: support,
                                        mode,
                                        ...(isProbe && { testDependencies: true }),
                                        ...Struct.pick(options, ['artifactsPath']),
                                        ...(group === 'bench' && NxWorkspace.benchmarkPaths({ root: dir, name }, context)),
                                        ...(suitePackage !== undefined && { suitePackage }),
                                    },
                                    configurations: { ...configurations, ...(suites[dir]?.manifest === file && suites[dir].ui === true && ui) },
                                    metadata: { description: `Runs Blender host ${runs} against ${file} built by ${packTarget}` },
                                } satisfies TargetConfiguration,
                            };
                        }),
                );
            const hosted = (targets: readonly { readonly verb: string }[]) => ({
                metadata: { ...(Array.isReadonlyArrayNonEmpty(platforms) && { platforms }), ...(Array.isReadonlyArrayNonEmpty(targets) && { host: 'blender' }) },
                ...(targets.some(({ verb }) => verb === 'bench') && { tags: ['bench:host'] }),
            });
            const ownSuites = Array.fromNullishOr(owner).flatMap((workspace) => suiteTargets({ dir: root, workspace, dependsOn: [packTarget], name: projectName }));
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
                                    ...(names.has(root) && { dependsOn: [`^${targetName('build')}`] }),
                                    inputs: [{ dependentTasksOutputFiles: '**/*.whl', transitive: true }, ...inputs, NxWorkspace.fileset('LICENSE'), { env: 'MACOSX_DEPLOYMENT_TARGET' }],
                                    outputs: [NxWorkspace.fileset(outputPath, '{options.platform ?? .}', '*.zip')],
                                    options: { outputPath, wheelStore: options.wheelStore, ...(owner !== undefined && { workspace: owner }) },
                                    metadata: { description: `Packs ${file} archives through blender_ext.py build`, help: help('build') },
                                } satisfies TargetConfiguration,
                            },
                            {
                                verb: 'check',
                                merge: true,
                                target: {
                                    executor: nxExecutor('run'),
                                    cache: true,
                                    options: { commands: [{ command: ['uv', ...Manifest.builder, 'validate', root], cwd: '.' }], parallel: true },
                                    inputs,
                                    metadata: { description: `Validates ${file} through blender_ext.py validate`, help: help('validate') },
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
                                                  `curl --fail-with-body -X POST --variable %${options.credential} --expand-header 'Authorization: bearer {{${options.credential}}}' -F version_file=@{args.file} ${quoteShellArg(new URL(`api/v1/extensions/${encodeURIComponent(declared.id)}/versions/upload/`, options.storeUrl).href)}`,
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
                        suiteDirs(file)
                            .flatMap((dir) => {
                                const suiteName = names.get(dir) ?? `${declared.id}-tests`;
                                return Array.fromNullishOr(ownerOf(dir) ?? owner).map((workspace) => ({ dir, suiteName, targets: suiteTargets({ dir, workspace, dependsOn: [{ projects: [ownerRef], target: packTarget }], name: suiteName }) }));
                            })
                            .filter(({ targets }) => Array.isReadonlyArrayNonEmpty(targets)),
                        ({ dir, suiteName, targets }) => [dir, { name: suiteName, implicitDependencies: [ownerRef], ...hosted(targets), targets }],
                    ),
                },
                sources: Array.dedupe([escapeGlob(file), '**/uv.lock', ...roots.map((dir) => located(dir, Pyproject.file)), ...Array.cartesianWith([root, ...suiteDirs(file)], [Pyproject.file, PATTERNS], located)]),
                executables: ['uv', 'blender_ext.py'],
            };
        });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
