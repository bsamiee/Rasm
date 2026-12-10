import { join, posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { paths } from '@rasm/nx/workspace/paths';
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
        configurations: { ui: { mode: 'ui' } },
    },
    bench: {
        verb: 'bench',
        mode: 'bench',
        runs: 'benchmarks',
        configurations: {
            gpu: { mode: 'bench', gpuBackend: 'metal' },
            viewport: { mode: 'viewport' },
            smoke: { mode: 'bench', smoke: true },
        },
    },
} as const;
const PATTERNS = `{${Record.keys(SUITES).join(',')}}_*.py`;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        ...Struct.Record(['wheelStore', 'testSupport', 'artifactsPath', 'baselinesPath'], Schema.optionalKey(Schema.NonEmptyString)),
        ...Record.map({ outputPath: '{projectRoot}', credential: 'BLENDER_EXTENSIONS_TOKEN', testsRoot: 'tests' }, (fallback) => Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed(fallback)))),
        storeUrl: Manifest.store,
        suites: Schema.Record(Schema.NonEmptyString, Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const located = (dir: string, name: string) => posix.join(escapeGlob(dir), name);
const locked = (workspace: string) => ['uv.lock', Pyproject.file].map((name) => paths.fileset(posix.join(workspace, name)));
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
        const { workspaceRoot, glob, relativize, exec, input, executor, nxExecutor, targetName, targetGlob, resolveOutput, publish, install, options } = context;
        const testsRoot = paths.normalizeRoot(options.testsRoot);
        const suiteDirs = new Map(
            missed.map((file) => {
                const root = paths.normalizeRoot(posix.dirname(file));
                const explicit = Record.keys(Record.filter(options.suites, (manifest) => paths.normalizeRoot(manifest) === paths.normalizeRoot(file)));
                return [file, Array.dedupe([posix.join(testsRoot, root), ...explicit].map(paths.normalizeRoot)).filter((dir) => dir !== root && options.testSupport !== undefined)] as const;
            }),
        );
        const dirs = Array.dedupe([...missed.map((file) => paths.normalizeRoot(posix.dirname(file))), ...[...suiteDirs.values()].flat()]);
        const globs = ['**/uv.lock', ...Array.cartesianWith(dirs, [Pyproject.file, PATTERNS], located)];
        const found = new Map(Iterator.zip([globs, yield* glob(globs)]));
        const roots = (found.get('**/uv.lock') ?? []).map((lock) => paths.normalizeRoot(posix.dirname(lock))).toSorted((left, right) => paths.ancestors(left).length - paths.ancestors(right).length);
        const [tools, listed, declaredNames] = yield* Effect.all(
            [
                Effect.forEach(['uv', 'blender_ext.py'], (tool) => Effect.promise(() => which(tool, { nothrow: true }))),
                Effect.forEach(
                    roots,
                    (root) =>
                        run(['uv', '--color', 'never', 'workspace', 'list', '--paths'], { cwd: join(workspaceRoot, root) }).pipe(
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
                            Effect.map((name) => [paths.normalizeRoot(posix.dirname(file)), name] as const),
                        ),
                    { concurrency: 'unbounded' },
                ),
            ],
            { concurrency: 'unbounded' },
        );
        const installed = tools.filter(Predicate.isNotNull);
        const members = new Map(listed.flat());
        const names = new Map(declaredNames);
        const ownerOf = (dir: string) => members.get(dir) ?? paths.ancestorsOrSelf(dir).find((each) => roots.includes(each));
        const packTarget = targetName('pack');
        return Effect.fnUntraced(function* (file: string) {
            const root = paths.normalizeRoot(posix.dirname(file));
            const declared = yield* Manifest.parse(yield* fs.readFileString(join(workspaceRoot, file)), file);
            const isProbe = root === testsRoot || root.startsWith(`${testsRoot}/`) || Array.isReadonlyArrayNonEmpty(found.get(located(root, PATTERNS)) ?? []);
            const projectName = names.get(root) ?? declared.id;
            const owner = ownerOf(root);
            const ownerRef = paths.projectAt(root);
            const platforms = declared.nodePlatforms;
            const source = input(root);
            const inputs = [source, `^${source}`, ...Array.fromNullishOr(owner).flatMap(locked), { runtime: Manifest.runtime }];
            const outputPath = resolveOutput(options.outputPath, root, projectName);
            const suites = (dir: string, workspace: string, dependsOn: NonNullable<TargetConfiguration['dependsOn']>) =>
                Array.fromNullishOr(options.testSupport).flatMap((testSupport) =>
                    Record.keys(SUITES)
                        .filter((prefix) => (found.get(located(dir, PATTERNS)) ?? []).some((each) => posix.basename(each).startsWith(`${prefix}_`)))
                        .map((prefix) => {
                            const spec = SUITES[prefix];
                            return {
                                verb: spec.verb,
                                standalone: true,
                                target: {
                                    executor: executor('test-host'),
                                    cache: false,
                                    parallelism: false,
                                    dependsOn,
                                    inputs: ['default', { dependentTasksOutputFiles: ARCHIVE_OUTPUTS }, paths.fileset(paths.normalizeRoot(testSupport), '**/*'), ...locked(workspace)],
                                    options: {
                                        manifest: file,
                                        workspace,
                                        testSupport: paths.normalizeRoot(testSupport),
                                        ...(options.artifactsPath !== undefined && { artifactsPath: options.artifactsPath }),
                                        mode: spec.mode,
                                    },
                                    configurations: spec.configurations,
                                    metadata: { description: `Runs Blender host ${spec.runs} via rasm-blender-pytest against ${file} built by ${packTarget}` },
                                } satisfies TargetConfiguration,
                            };
                        }),
                );
            return {
                projects: {
                    [root]: {
                        name: projectName,
                        ...(Array.isReadonlyArrayNonEmpty(platforms) && { metadata: { platforms } }),
                        ...(!isProbe && { release: { version: { versionActionsOptions: { storeUrl: options.storeUrl.href } } } }),
                        targets: [
                            {
                                verb: 'pack',
                                release: !isProbe,
                                target: {
                                    executor: executor('pack'),
                                    cache: true,
                                    ...(names.has(root) && { dependsOn: [`^${targetGlob('build')}`] }),
                                    inputs: [{ dependentTasksOutputFiles: '**/*.whl', transitive: true }, ...inputs],
                                    outputs: [paths.fileset(outputPath, '*.zip')],
                                    options: { outputPath, ...(owner !== undefined && { workspace: owner }), ...(options.wheelStore !== undefined && { wheelStore: options.wheelStore }) },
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
                            ...Array.fromNullishOr(owner).flatMap((workspace) => suites(root, workspace, [packTarget])),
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
                        (suiteDirs.get(file) ?? []).flatMap((dir) => Array.fromNullishOr(ownerOf(dir) ?? owner).map((workspace) => ({ dir, targets: suites(dir, workspace, [{ projects: [ownerRef], target: packTarget }]) }))).filter(({ targets }) => Array.isReadonlyArrayNonEmpty(targets)),
                        ({ dir, targets }) => [dir, { name: names.get(dir) ?? `${declared.id}-tests`, implicitDependencies: [ownerRef], ...(Array.isReadonlyArrayNonEmpty(platforms) && { metadata: { platforms } }), targets }],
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
