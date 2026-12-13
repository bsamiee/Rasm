import { join, posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, FileSystem, Predicate, Record, Schema, String, Struct } from 'effect';
import { Manifest } from '#/manifest';
import { Pyproject } from '#/pyproject';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ARCHIVE_OUTPUTS = '**/[!.]*.zip';
const SUITES = {
    test: {
        verb: 'test-host',
        mode: 'headless',
        runs: 'tests',
        configurations: {},
        ui: { ui: { mode: 'ui' } },
    },
    bench: {
        verb: 'bench',
        mode: 'bench',
        runs: 'benchmarks',
        configurations: {
            update: { mode: 'bench', updateBaseline: true },
            gpu: { mode: 'bench', gpuBackend: 'auto', debugCycles: true },
            smoke: { mode: 'bench', smoke: true },
        },
        ui: { viewport: { mode: 'viewport', gpuBackend: 'auto' } },
    },
} as const;
const PATTERNS = `{${Record.keys(SUITES).join(',')}}_*.py`;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        ...Struct.Record(['testSupport', 'artifactsPath', 'baselinesPath', 'ledgerPath'], Schema.optionalKey(Schema.NonEmptyString)),
        ...Record.map({ outputPath: '{projectRoot}', wheelStore: '.cache/blender/wheels', credential: 'BLENDER_EXTENSIONS_TOKEN', testsRoot: 'tests' }, (fallback) => Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed(fallback)))),
        storeUrl: Manifest.store,
        suites: Schema.Record(Schema.NonEmptyString, Schema.Struct({ manifest: Schema.NonEmptyString, ui: Schema.optionalKey(Schema.Boolean) })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const located = (dir: string, name: string) => posix.join(escapeGlob(dir), name);
const locked = (workspace: string) => ['uv.lock', Pyproject.file].map((name) => NxWorkspace.fileset(posix.join(workspace, name)));
const help = (verb: string) => ({ command: `uv ${Manifest.builder.map(quoteShellArg).join(' ')} ${verb} --help`, example: {} });

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: `**/${Manifest.file}`,
    options: Options,
    technology: 'blender',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const [fs, { run }, { default: which }] = yield* Effect.all([FileSystem.FileSystem, Effect.promise(() => import('@rasm/process/child/run')), Effect.promise(() => import('which'))]);
        const { workspaceRoot, glob, relativize, exec, input, executor, nxExecutor, targetName, resolveOutput, publish, install, options } = context;
        const testsRoot = NxWorkspace.normalizeRoot(options.testsRoot);
        const vendorFiles = [Manifest.vendorScript, `${Manifest.vendorScript}.lock`];
        const vendorInputs = NxWorkspace.isWorkspacePath(relativize(Manifest.vendorScript))
            ? vendorFiles.map((file) => NxWorkspace.fileset(relativize(file)))
            : [
                  {
                      runtime: ['node', '-e', "const {createHash}=require('node:crypto'); const {readFileSync}=require('node:fs'); for (const file of process.argv.slice(1)) console.log(createHash('sha256').update(readFileSync(file)).digest('hex'));", ...vendorFiles].map(quoteShellArg).join(' '),
                  },
              ];
        const configuredSuites = Record.mapEntries(options.suites, (suite, dir) => [NxWorkspace.normalizeRoot(dir), { ...suite, manifest: NxWorkspace.normalizeRoot(suite.manifest) }]);
        const suiteDirs = new Map(
            missed.map((file) => {
                const root = NxWorkspace.normalizeRoot(posix.dirname(file));
                const manifest = NxWorkspace.normalizeRoot(file);
                const explicit = Record.keys(Record.filter(configuredSuites, (suite) => suite.manifest === manifest));
                return [file, Array.dedupe([posix.join(testsRoot, root), ...explicit].map(NxWorkspace.normalizeRoot)).filter((dir) => dir !== root && options.testSupport !== undefined)] as const;
            }),
        );
        const dirs = Array.dedupe([...missed.map((file) => NxWorkspace.normalizeRoot(posix.dirname(file))), ...[...suiteDirs.values()].flat()]);
        const globs = ['**/uv.lock', ...Array.cartesianWith(dirs, [Pyproject.file, PATTERNS], located)];
        const found = new Map(Iterator.zip([globs, yield* glob(globs)]));
        const roots = (found.get('**/uv.lock') ?? []).map((lock) => NxWorkspace.normalizeRoot(posix.dirname(lock))).toSorted((left, right) => NxWorkspace.ancestors(left).length - NxWorkspace.ancestors(right).length);
        const [tools, listed, declaredNames] = yield* Effect.all(
            [
                Effect.forEach(['uv', 'blender_ext.py'], (tool) => Effect.promise(() => which(tool, { nothrow: true }))),
                Effect.forEach(
                    roots,
                    (root) =>
                        run(['uv', '--color', 'never', 'workspace', 'list', '--project', '.', '--paths'], { cwd: join(workspaceRoot, root) }).pipe(
                            Effect.map(({ stdout }) =>
                                Array.fromIterable(String.linesIterator(stdout))
                                    .filter(String.isNonEmpty)
                                    .map((member) => [relativize(member), root] as const),
                            ),
                        ),
                    { concurrency: 'unbounded' },
                ),
                Effect.forEach(
                    dirs.flatMap((dir) => found.get(located(dir, Pyproject.file)) ?? []),
                    (file) =>
                        fs.readFileString(join(workspaceRoot, file)).pipe(
                            Effect.flatMap((text) => Pyproject.parse(text, file)),
                            Effect.map(({ project }) => project?.name),
                            Effect.orElseSucceed(() => undefined),
                            Effect.map((name) => [NxWorkspace.normalizeRoot(posix.dirname(file)), name] as const),
                        ),
                    { concurrency: 'unbounded' },
                ),
            ],
            { concurrency: 'unbounded' },
        );
        const installed = tools.filter(Predicate.isNotNull);
        const members = new Map(listed.flat());
        const names = new Map(declaredNames);
        const ownerOf = (dir: string) =>
            NxWorkspace.ancestorsOrSelf(dir)
                .map((each) => members.get(each) ?? (roots.includes(each) ? each : undefined))
                .find(Predicate.isNotUndefined);
        const packTarget = targetName('pack');
        return Effect.fnUntraced(function* (file: string) {
            const root = NxWorkspace.normalizeRoot(posix.dirname(file));
            const manifest = NxWorkspace.normalizeRoot(file);
            const declared = yield* Manifest.parse(yield* fs.readFileString(join(workspaceRoot, file)), file);
            const isProbe = root === testsRoot || root.startsWith(`${testsRoot}/`) || Array.isReadonlyArrayNonEmpty(found.get(located(root, PATTERNS)) ?? []);
            const projectName = names.get(root) ?? declared.id;
            const owner = ownerOf(root);
            const ownerRef = NxWorkspace.projectAt(root);
            const lockFile = owner === undefined || !Array.isReadonlyArrayNonEmpty(found.get(located(root, Pyproject.file)) ?? []) ? undefined : posix.join(owner, 'uv.lock');
            const supported = declared.locked(lockFile === undefined ? undefined : yield* Effect.flatMap(fs.readFileString(join(workspaceRoot, lockFile)), (text) => Manifest.lock(text, lockFile)));
            const platforms = Manifest.hosts(supported ?? []);
            const source = input(root);
            const inputs = [source, `^${source}`, ...Array.fromNullishOr(owner).flatMap(locked), { runtime: 'uv --color never --project . self version --short' }, { runtime: Manifest.runtime }];
            const outputPath = resolveOutput(options.outputPath, root, projectName);
            const suites = ({ dir, workspace, dependsOn, suiteName }: { readonly dir: string; readonly workspace: string; readonly dependsOn: NonNullable<TargetConfiguration['dependsOn']>; readonly suiteName: string }) =>
                Array.fromNullishOr(options.testSupport).flatMap((testSupport) =>
                    Record.keys(SUITES)
                        .filter((prefix) => (found.get(located(dir, PATTERNS)) ?? []).some((each) => posix.basename(each).startsWith(`${prefix}_`)))
                        .map((prefix) => {
                            const spec = SUITES[prefix];
                            const configured = configuredSuites[dir];
                            const suitePackage = members.get(dir) === workspace ? names.get(dir) : undefined;
                            return {
                                verb: spec.verb,
                                target: {
                                    executor: executor('test-host'),
                                    cache: false,
                                    parallelism: false,
                                    dependsOn,
                                    inputs: ['default', { dependentTasksOutputFiles: ARCHIVE_OUTPUTS }, NxWorkspace.fileset(NxWorkspace.normalizeRoot(testSupport), '**/*'), ...locked(workspace)],
                                    options: {
                                        manifest: file,
                                        workspace,
                                        testSupport: NxWorkspace.normalizeRoot(testSupport),
                                        ...(isProbe && { testDependencies: true }),
                                        ...(options.artifactsPath !== undefined && { artifactsPath: options.artifactsPath }),
                                        ...(prefix === 'bench' && NxWorkspace.benchmarkPaths({ root: dir, name: suiteName }, context)),
                                        ...(suitePackage !== undefined && { suitePackage }),
                                        mode: spec.mode,
                                    },
                                    configurations: { ...spec.configurations, ...(configured?.manifest === manifest && configured.ui === true && spec.ui) },
                                    metadata: { description: `Runs Blender host ${spec.runs} against ${file} built by ${packTarget}` },
                                } satisfies TargetConfiguration,
                            };
                        }),
                );
            const ownSuites = Array.fromNullishOr(owner).flatMap((workspace) => suites({ dir: root, workspace, dependsOn: [packTarget], suiteName: projectName }));
            const ownBench = ownSuites.some(({ verb }) => verb === 'bench');
            return {
                projects: {
                    [root]: {
                        name: projectName,
                        ...((Array.isReadonlyArrayNonEmpty(platforms) || ownSuites.length > 0) && {
                            metadata: {
                                ...(Array.isReadonlyArrayNonEmpty(platforms) && { platforms }),
                                ...(ownSuites.length > 0 && { host: 'blender' }),
                            },
                        }),
                        ...(ownBench && { tags: ['bench:host'] }),
                        ...(!isProbe && { release: { version: { versionActionsOptions: { storeUrl: options.storeUrl.href, ...(supported !== undefined && { platforms: supported }) } } } }),
                        targets: [
                            {
                                verb: 'pack',
                                release: !isProbe,
                                target: {
                                    executor: executor('pack'),
                                    cache: true,
                                    ...(names.has(root) && { dependsOn: [`^${targetName('build')}`] }),
                                    inputs: [{ dependentTasksOutputFiles: '**/*.whl', transitive: true }, ...inputs, NxWorkspace.fileset('LICENSE'), { env: 'MACOSX_DEPLOYMENT_TARGET' }, ...vendorInputs],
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
                                      install({ dependsOn: [packTarget], metadata: { description: 'Installs the built archive through blender --command extension install-file', help: { command: 'blender --command extension install-file --help', example: {} } } }),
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
                        (suiteDirs.get(file) ?? [])
                            .flatMap((dir) => {
                                const suiteName = names.get(dir) ?? `${declared.id}-tests`;
                                return Array.fromNullishOr(ownerOf(dir) ?? owner).map((workspace) => ({ dir, suiteName, targets: suites({ dir, workspace, dependsOn: [{ projects: [ownerRef], target: packTarget }], suiteName }) }));
                            })
                            .filter(({ targets }) => Array.isReadonlyArrayNonEmpty(targets)),
                        ({ dir, suiteName, targets }) => [
                            dir,
                            {
                                name: suiteName,
                                implicitDependencies: [ownerRef],
                                metadata: { ...(Array.isReadonlyArrayNonEmpty(platforms) && { platforms }), host: 'blender' },
                                ...(targets.some(({ verb }) => verb === 'bench') && { tags: ['bench:host'] }),
                                targets,
                            },
                        ],
                    ),
                },
                sources: Array.dedupe([escapeGlob(file), '**/uv.lock', ...[root, ...roots].map((dir) => located(dir, Pyproject.file)), located(root, PATTERNS), ...(suiteDirs.get(file) ?? []).flatMap((dir) => [located(dir, PATTERNS), located(dir, Pyproject.file)])]),
                installed,
            };
        });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
