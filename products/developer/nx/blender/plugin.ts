import { join, posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { paths } from '@rasm/nx/paths';
import { createPlugin } from '@rasm/nx/plugin';
import { run } from '@rasm/process/run';
import { Array, Effect, FileSystem, Predicate, Record, Schema, String, Struct } from 'effect';
import which from 'which';
import { Manifest } from '#/manifest';
import { Pyproject } from '#/pyproject';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ARCHIVE_OUTPUTS = '**/[!.]*.zip';
const MODES = {
    case: { verb: 'test-host', parallel: true, runs: 'tests' },
    ui: { verb: 'test-host', parallel: false, runs: 'tests' },
    bench: { verb: 'bench', parallel: false, runs: 'benchmarks' },
};
const CASES = `{${Record.keys(MODES).join(',')}}_*.py`;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct({
        ...Struct.Record(['wheelStore', 'testSupport', 'artifactsPath', 'packTargetName', 'checkTargetName', 'installTargetName', 'testHostTargetName', 'benchTargetName', 'cleanTargetName', 'attachTargetName'], Schema.optionalKey(Schema.NonEmptyString)),
        ...Record.map({ outputPath: '{projectRoot}', storeUrl: Manifest.store, credential: 'BLENDER_EXTENSIONS_TOKEN', testsRoot: 'tests' }, (fallback) => Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed(fallback)))),
        suites: Schema.optionalKey(Schema.Record(Schema.NonEmptyString, Schema.NonEmptyString)),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const locked = (workspace: string) => ['uv.lock', Pyproject.file].map((name) => `{workspaceRoot}/${escapeGlob(posix.join(workspace, name))}`);
const help = (verb: string) => ({ command: `uv ${Manifest.builder.map(quoteShellArg).join(' ')} ${verb} --help`, example: {} });

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: `**/${Manifest.file}`,
    options: Options,
    technology: 'blender',
    versionActions: true,
    prepare: (missed, context) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const { workspaceRoot, glob, relativize, options } = context;
            const suites = new Map(
                missed.map((file) => {
                    const root = paths.normalizeRoot(posix.dirname(file));
                    const explicit = Record.keys(Record.filter(options.suites ?? {}, (manifest) => paths.normalizeRoot(manifest) === paths.normalizeRoot(file)));
                    return [file, Array.dedupe([posix.join(options.testsRoot, root), ...explicit].map(paths.normalizeRoot)).filter((dir) => dir !== root && options.testSupport !== undefined)] as const;
                }),
            );
            const dirs = Array.dedupe([...missed.map((file) => paths.normalizeRoot(posix.dirname(file))), ...[...suites.values()].flat()]);
            const [locks = [], ...globbed] = yield* glob(['**/uv.lock', ...dirs.map((dir) => posix.join(escapeGlob(dir), Pyproject.file)), ...dirs.map((dir) => posix.join(escapeGlob(dir), CASES))]);
            const roots = locks.map((lock) => paths.normalizeRoot(posix.dirname(lock))).toSorted((left, right) => paths.ancestors(left).length - paths.ancestors(right).length);
            const pyprojects = globbed.slice(0, dirs.length).flat();
            const [installed, listed, names] = yield* Effect.all(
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
                        pyprojects,
                        (file) =>
                            fs.readFileString(join(workspaceRoot, file)).pipe(
                                Effect.flatMap((text) => Pyproject.parse(text, file)),
                                Effect.map(({ project }) => project?.name),
                                Effect.orElseSucceed(() => undefined),
                            ),
                        { concurrency: 'unbounded' },
                    ),
                ],
                { concurrency: 'unbounded' },
            );
            return {
                installed: installed.filter(Predicate.isNotNull),
                roots,
                members: new Map(listed.flat()),
                suites,
                cases: new Map(Array.zip(dirs, globbed.slice(dirs.length))),
                names: new Map(
                    Array.zip(
                        pyprojects.map((file) => paths.normalizeRoot(posix.dirname(file))),
                        names,
                    ),
                ),
            };
        }),
    nodes: (file, context, prepared) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const { workspaceRoot, exec, input, executor, nxExecutor, targetName, resolveOutput, options } = context;
            const root = paths.normalizeRoot(posix.dirname(file));
            const declared = yield* Manifest.parse(yield* fs.readFileString(join(workspaceRoot, file)), file);
            const isProbe = Array.isReadonlyArrayNonEmpty(prepared.cases.get(root) ?? []);
            const projectName = prepared.names.get(root) ?? declared.id;
            const ownerOf = (dir: string) => prepared.members.get(dir) ?? [dir, ...paths.ancestors(dir)].find((each) => prepared.roots.includes(each));
            const owner = ownerOf(root);
            const ownerRef = `directory:${escapeGlob(root)}`;
            const packTarget = targetName('pack');
            const platforms = declared.nodePlatforms;
            const source = input(root);
            const inputs = [source, `^${source}`, ...Array.fromNullishOr(owner).flatMap(locked), { runtime: Manifest.runtime }];
            const outputPath = resolveOutput(options.outputPath, root, projectName);
            const suites = (dir: string, workspace: string, dependsOn: NonNullable<TargetConfiguration['dependsOn']>) =>
                Array.fromNullishOr(options.testSupport).flatMap((testSupport) => {
                    const present = Record.keys(MODES).filter((mode) => (prepared.cases.get(dir) ?? []).some((each) => posix.basename(each).startsWith(`${mode}_`)));
                    return Record.toEntries(Array.groupBy(present, (mode) => MODES[mode].verb)).map(([verb, [mode, ...rest]]) => ({
                        verb,
                        standalone: true,
                        target: {
                            executor: executor('test-host'),
                            cache: false,
                            ...([mode, ...rest].some((each) => !MODES[each].parallel) && { parallelism: false }),
                            dependsOn,
                            inputs: ['default', { dependentTasksOutputFiles: ARCHIVE_OUTPUTS }, `{workspaceRoot}/${posix.join(escapeGlob(paths.normalizeRoot(testSupport)), '**/*')}`, ...locked(workspace)],
                            options: { manifest: file, workspace, testSupport: paths.normalizeRoot(testSupport), ...(options.artifactsPath !== undefined && { artifactsPath: options.artifactsPath }), mode },
                            ...(Array.isReadonlyArrayNonEmpty(rest) && { configurations: Record.fromIterableWith(rest, (each) => [each, { mode: each }]) }),
                            metadata: { description: `Runs Blender host ${MODES[mode].runs} against ${file} built by ${packTarget}` },
                        } satisfies TargetConfiguration,
                    }));
                });
            return {
                projects: {
                    [root]: {
                        name: projectName,
                        ...(platforms !== undefined && { metadata: { platforms } }),
                        ...(!isProbe && { release: { version: { versionActionsOptions: { manifest: Manifest.file, storeUrl: options.storeUrl } } } }),
                        targets: [
                            {
                                verb: 'pack',
                                release: !isProbe,
                                target: {
                                    executor: executor('pack'),
                                    cache: true,
                                    ...(prepared.names.has(root) && { dependsOn: ['^build'] }),
                                    inputs: [{ dependentTasksOutputFiles: '**/*.whl', transitive: true }, ...inputs],
                                    outputs: [posix.join('{workspaceRoot}', escapeGlob(outputPath), '*.zip')],
                                    options: { outputPath, manifest: file, ...(owner !== undefined && { workspace: owner }), ...(options.wheelStore !== undefined && { wheelStore: options.wheelStore }) },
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
                                      {
                                          verb: 'install',
                                          target: {
                                              executor: executor('install'),
                                              dependsOn: [packTarget],
                                              inputs: [{ dependentTasksOutputFiles: ARCHIVE_OUTPUTS }],
                                              options: { manifest: file },
                                              metadata: { description: 'Installs the built archive through blender --command extension install-file', help: { command: 'blender --command extension install-file --help', example: {} } },
                                          } satisfies TargetConfiguration,
                                      },
                                      {
                                          name: 'nx-release-publish',
                                          target: {
                                              executor: nxExecutor('release-publish'),
                                              dependsOn: [packTarget],
                                              inputs: [{ dependentTasksOutputFiles: ARCHIVE_OUTPUTS }],
                                              options: {
                                                  commands: [
                                                      `curl --fail-with-body -X POST --variable %${options.credential} --expand-header 'Authorization: bearer {{${options.credential}}}' -F version_file=@{args.file} ${quoteShellArg(`${options.storeUrl.replace(/\/+$/u, '')}/api/v1/extensions/${encodeURIComponent(declared.id)}/versions/upload/`)}`,
                                                  ],
                                                  credentials: [options.credential],
                                              },
                                              metadata: { description: `Publishes packed ${declared.id} archives to ${options.storeUrl}`, help: { command: `${exec} nx run --help`, example: { options: { dryRun: true } } } },
                                          } satisfies TargetConfiguration,
                                      },
                                  ]),
                        ],
                    },
                    ...Record.fromIterableWith(
                        (prepared.suites.get(file) ?? []).flatMap((dir) => Array.fromNullishOr(ownerOf(dir) ?? owner).map((workspace) => ({ dir, targets: suites(dir, workspace, [{ projects: [ownerRef], target: packTarget }]) }))).filter(({ targets }) => Array.isReadonlyArrayNonEmpty(targets)),
                        ({ dir, targets }) => [dir, { name: prepared.names.get(dir) ?? `${declared.id}-tests`, implicitDependencies: [ownerRef], ...(platforms !== undefined && { metadata: { platforms } }), targets }],
                    ),
                },
                sources: Array.dedupe([
                    escapeGlob(file),
                    '**/uv.lock',
                    ...[root, ...prepared.roots].map((dir) => escapeGlob(posix.join(dir, Pyproject.file))),
                    posix.join(escapeGlob(root), CASES),
                    ...(prepared.suites.get(file) ?? []).flatMap((dir) => [posix.join(escapeGlob(dir), CASES), escapeGlob(posix.join(dir, Pyproject.file))]),
                ]),
                installed: prepared.installed,
            };
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
