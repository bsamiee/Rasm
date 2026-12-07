import { join, posix } from 'node:path';
import { escapeGlob, normalizePath, type TargetConfiguration } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { createPlugin } from '@rasm/nx/plugin';
import { Array, Cause, Effect, FileSystem, Record, Schema } from 'effect';
import { Toml } from 'effect/encoding';
import { manifest } from '#/manifest';
import { resolveWorkspaces } from '#/workspace';

// --- [TYPES] ---------------------------------------------------------------------------

interface Prepared {
    readonly installed: readonly string[];
    readonly workspaces: Effect.Success<ReturnType<typeof resolveWorkspaces>>;
    readonly suitesByManifest: ReadonlyMap<string, readonly string[]>;
    readonly pyprojectFiles: ReadonlySet<string>;
    readonly casesByDir: ReadonlyMap<string, readonly string[]>;
    readonly projectNames: ReadonlyMap<string, string | undefined>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PYPROJECT = 'pyproject.toml';
const DEFAULT_CREDENTIAL = 'BLENDER_EXTENSIONS_TOKEN';
const DEFAULT_TESTS_ROOT = 'tests';
const ARCHIVE_OUTPUTS = '**/[!.]*.zip';

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    outputPath: Schema.optionalKey(Schema.NonEmptyString),
    wheelStore: Schema.optionalKey(Schema.NonEmptyString),
    storeUrl: Schema.optionalKey(Schema.NonEmptyString),
    credential: Schema.optionalKey(Schema.NonEmptyString),
    testSupport: Schema.optionalKey(Schema.NonEmptyString),
    artifactsPath: Schema.optionalKey(Schema.NonEmptyString),
    testsRoot: Schema.optionalKey(Schema.NonEmptyString),
    suites: Schema.optionalKey(Schema.Record(Schema.NonEmptyString, Schema.NonEmptyString)),
    packTargetName: Schema.optionalKey(Schema.NonEmptyString),
    checkTargetName: Schema.optionalKey(Schema.NonEmptyString),
    installTargetName: Schema.optionalKey(Schema.NonEmptyString),
    testHostTargetName: Schema.optionalKey(Schema.NonEmptyString),
    benchTargetName: Schema.optionalKey(Schema.NonEmptyString),
    cleanTargetName: Schema.optionalKey(Schema.NonEmptyString),
    attachTargetName: Schema.optionalKey(Schema.NonEmptyString),
});

const PyprojectName = Schema.Struct({
    project: Schema.Struct({ name: Schema.NonEmptyString }).pipe(Schema.optionalKey),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const normalizeDir = (value: string): string => posix.normalize(normalizePath(value)).replace(/\/$/u, '') || '.';

const joinDir = (dir: string, segment: string): string => (dir === '.' ? segment : posix.join(dir, segment));

const globDir = (dir: string, pattern: string): string => (dir === '.' ? pattern : posix.join(escapeGlob(dir), pattern));

const caseModes = (files: readonly string[]) => {
    const names = files.map((file) => posix.basename(file));
    return {
        hasCase: names.some((name) => name.startsWith('case_')),
        hasUi: names.some((name) => name.startsWith('ui_')),
        hasBench: names.some((name) => name.startsWith('bench_')),
    };
};

const suiteTargets = ({
    executor,
    manifestFile,
    workspaceRoot,
    packTarget,
    dependsOn,
    testSupport,
    artifactsPath,
    modes,
}: {
    readonly executor: string;
    readonly manifestFile: string;
    readonly workspaceRoot: string;
    readonly packTarget: string;
    readonly dependsOn: NonNullable<TargetConfiguration['dependsOn']>;
    readonly testSupport: string;
    readonly artifactsPath: string | undefined;
    readonly modes: ReturnType<typeof caseModes>;
}) => {
    const inputs: NonNullable<TargetConfiguration['inputs']> = [
        'default',
        { dependentTasksOutputFiles: ARCHIVE_OUTPUTS },
        posix.join('{workspaceRoot}', globDir(testSupport, '**/*')),
        posix.join('{workspaceRoot}', escapeGlob(joinDir(workspaceRoot, 'uv.lock'))),
        posix.join('{workspaceRoot}', escapeGlob(joinDir(workspaceRoot, PYPROJECT))),
    ];
    const baseOptions = { manifest: manifestFile, workspace: workspaceRoot, testSupport, ...(artifactsPath !== undefined && { artifactsPath }) };
    return [
        ...(modes.hasCase || modes.hasUi
            ? [
                  {
                      verb: 'test-host',
                      standalone: true,
                      target: {
                          executor,
                          cache: false,
                          ...(modes.hasUi && { parallelism: false }),
                          dependsOn,
                          inputs,
                          options: { ...baseOptions, mode: modes.hasCase ? 'case' : 'ui' },
                          ...(modes.hasCase && modes.hasUi && { configurations: { ui: { mode: 'ui' } } }),
                          metadata: { description: `Runs Blender host tests against ${manifestFile} built by ${packTarget}` },
                      } satisfies TargetConfiguration,
                  },
              ]
            : []),
        ...(modes.hasBench
            ? [
                  {
                      verb: 'bench',
                      standalone: true,
                      target: {
                          executor,
                          cache: false,
                          parallelism: false,
                          dependsOn,
                          inputs,
                          options: { ...baseOptions, mode: 'bench' },
                          metadata: { description: `Runs Blender host benchmarks against ${manifestFile} built by ${packTarget}` },
                      } satisfies TargetConfiguration,
                  },
              ]
            : []),
    ];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: `**/${manifest.file}`,
    options: Options,
    technology: 'blender',
    versionActions: true,
    prepare: Effect.fnUntraced(function* (missed, options, context) {
        const fs = yield* FileSystem.FileSystem;
        const { workspaceRoot, multiGlob } = context;
        const testsRoot = options.testsRoot ?? DEFAULT_TESTS_ROOT;
        const configuredSuites = options.suites ?? {};
        const { default: which } = yield* Effect.tryPromise({
            try: () => import('which'),
            catch: (cause) => new Cause.UnknownError(cause, 'Failed to load executable locator'),
        });
        const [uvBin, blenderExtBin, workspaces] = yield* Effect.all(
            [
                Effect.tryPromise({ try: () => which('uv', { nothrow: true }), catch: (cause) => new Cause.UnknownError(cause, 'Failed to locate uv on PATH') }),
                Effect.tryPromise({ try: () => which('blender_ext.py', { nothrow: true }), catch: (cause) => new Cause.UnknownError(cause, 'Failed to locate blender_ext.py on PATH') }),
                resolveWorkspaces(context),
            ],
            { concurrency: 'unbounded' },
        );
        const installed = [...Array.fromNullishOr(uvBin), ...Array.fromNullishOr(blenderExtBin)];
        const extensionRoots = missed.map((file) => normalizeDir(posix.dirname(file)));
        const suitesByManifest = new Map(
            missed.map((file, index) => {
                const extRoot = extensionRoots[index] ?? '.';
                if (options.testSupport === undefined) {
                    return [file, Array.empty<string>()] as const;
                }
                const mirrored = extRoot === '.' ? normalizeDir(testsRoot) : normalizeDir(posix.join(testsRoot, extRoot));
                const explicit = Record.toEntries(configuredSuites)
                    .filter(([, targetManifest]) => normalizeDir(targetManifest) === normalizeDir(file))
                    .map(([dir]) => normalizeDir(dir));
                return [file, Array.dedupe([mirrored, ...explicit]).filter((dir) => dir !== extRoot)] as const;
            }),
        );
        const allDirs = Array.dedupe([...extensionRoots, ...[...suitesByManifest.values()].flat()]);
        const globbed = yield* Effect.tryPromise({
            try: () => multiGlob([...allDirs.map((dir) => globDir(dir, PYPROJECT)), ...allDirs.map((dir) => globDir(dir, '{case,ui,bench}_*.py'))]),
            catch: (cause) => new Cause.UnknownError(cause, 'Failed to glob Blender extension metadata and test cases'),
        });
        const pyprojectFiles = new Set(globbed.slice(0, allDirs.length).flat());
        const casesByDir = new Map(allDirs.map((dir, index) => [dir, globbed[allDirs.length + index] ?? []] as const));
        const projectNames = new Map(
            yield* Effect.forEach(
                [...pyprojectFiles],
                (file) =>
                    fs.readFileString(join(workspaceRoot, file)).pipe(
                        Effect.flatMap((text) => Effect.fromResult(Toml.parse(text))),
                        Effect.flatMap(Schema.decodeUnknownEffect(PyprojectName)),
                        Effect.map((decoded) => [normalizeDir(posix.dirname(file)), decoded.project?.name] as const),
                        Effect.orElseSucceed(() => [normalizeDir(posix.dirname(file)), undefined] as const),
                    ),
                { concurrency: 'unbounded' },
            ),
        );
        return { installed, workspaces, suitesByManifest, pyprojectFiles, casesByDir, projectNames } satisfies Prepared;
    }),
    nodes: Effect.fnUntraced(function* (file, options, context, prepared: Prepared) {
        const fs = yield* FileSystem.FileSystem;
        const { workspaceRoot, exec, input, executor, nxExecutor, targetName, resolveOutput } = context;
        const root = normalizeDir(posix.dirname(file));
        const parsed = yield* manifest.parse(yield* fs.readFileString(join(workspaceRoot, file)), file);
        const ownModes = caseModes(prepared.casesByDir.get(root) ?? []);
        const isProbe = ownModes.hasCase || ownModes.hasUi || ownModes.hasBench;
        const hasPyproject = prepared.pyprojectFiles.has(joinDir(root, PYPROJECT));
        const projectName = prepared.projectNames.get(root) ?? parsed.id;
        const ownerWorkspace = prepared.workspaces.ownerOf(root);
        const source = input(root);
        const outputPath = resolveOutput(options.outputPath ?? '{projectRoot}', root, projectName);
        const storeUrl = options.storeUrl ?? manifest.defaultStore;
        const credential = options.credential ?? DEFAULT_CREDENTIAL;
        const testSupport = options.testSupport === undefined ? undefined : normalizeDir(options.testSupport);
        const packTarget = targetName('pack');
        const platforms = manifest.nodePlatforms(parsed.supported);
        const workspaceInputs: NonNullable<TargetConfiguration['inputs']> = ownerWorkspace === undefined ? [] : [`{workspaceRoot}/${escapeGlob(ownerWorkspace.lock)}`, `{workspaceRoot}/${escapeGlob(ownerWorkspace.manifest)}`];
        const baseInputs: NonNullable<TargetConfiguration['inputs']> = [source, `^${source}`, ...workspaceInputs, { runtime: manifest.runtimeHashCommand }];
        const uploadUrl = quoteShellArg(`${storeUrl.replace(/\/+$/u, '')}/api/v1/extensions/${encodeURIComponent(parsed.id)}/versions/upload/`);
        const uploadCommand = `curl --fail-with-body -X POST --variable %${credential} --expand-header 'Authorization: bearer {{${credential}}}' -F version_file=@{args.file} ${uploadUrl}`;
        const extensionTargets = [
            {
                verb: 'pack',
                release: !isProbe,
                target: {
                    executor: executor('pack'),
                    cache: true,
                    ...(hasPyproject && { dependsOn: ['^build'] }),
                    inputs: hasPyproject ? [...baseInputs.slice(0, 2), { dependentTasksOutputFiles: '**/*.whl', transitive: true }, ...baseInputs.slice(2)] : baseInputs,
                    outputs: [posix.join('{workspaceRoot}', escapeGlob(outputPath), '*.zip')],
                    options: {
                        outputPath,
                        manifest: file,
                        ...(ownerWorkspace !== undefined && { workspace: ownerWorkspace.root }),
                        ...(options.wheelStore !== undefined && { wheelStore: options.wheelStore }),
                    },
                    metadata: {
                        description: `Packs ${file} archives through blender_ext.py build`,
                        help: { command: `uv ${manifest.builderArgs.map(quoteShellArg).join(' ')} build --help`, example: {} },
                    },
                } satisfies TargetConfiguration,
            },
            {
                verb: 'check',
                merge: true,
                target: {
                    executor: nxExecutor('run'),
                    cache: true,
                    options: { commands: [{ command: Array.make('uv', ...manifest.builderArgs, 'validate', root), cwd: '.' }], parallel: true },
                    inputs: baseInputs,
                    metadata: {
                        description: `Validates ${file} through blender_ext.py validate`,
                        help: { command: `uv ${manifest.builderArgs.map(quoteShellArg).join(' ')} validate --help`, example: {} },
                    },
                } satisfies TargetConfiguration,
            },
            ...(isProbe && ownerWorkspace !== undefined && testSupport !== undefined ? suiteTargets({ executor: executor('test-host'), manifestFile: file, workspaceRoot: ownerWorkspace.root, packTarget, dependsOn: [packTarget], testSupport, artifactsPath: options.artifactsPath, modes: ownModes }) : []),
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
                              metadata: {
                                  description: 'Installs the built archive through blender --command extension install-file',
                                  help: { command: 'blender --command extension install-file --help', example: {} },
                              },
                          } satisfies TargetConfiguration,
                      },
                      {
                          name: 'nx-release-publish',
                          target: {
                              executor: nxExecutor('release-publish'),
                              dependsOn: [packTarget],
                              inputs: [{ dependentTasksOutputFiles: ARCHIVE_OUTPUTS }],
                              options: { commands: [uploadCommand], credentials: [credential] },
                              metadata: {
                                  description: `Publishes packed ${parsed.id} archives to ${storeUrl}`,
                                  help: { command: `${exec} nx run --help`, example: { options: { dryRun: true } } },
                              },
                          } satisfies TargetConfiguration,
                      },
                  ]),
        ];
        const candidateSuites = prepared.suitesByManifest.get(file) ?? [];
        const externalSuites =
            testSupport === undefined
                ? {}
                : Record.fromIterableWith(
                      candidateSuites.flatMap((suiteDir) => {
                          const modes = caseModes(prepared.casesByDir.get(suiteDir) ?? []);
                          const suiteWorkspace = prepared.workspaces.ownerOf(suiteDir) ?? ownerWorkspace;
                          return (!modes.hasCase && !modes.hasUi && !modes.hasBench) || suiteWorkspace === undefined ? [] : [{ suiteDir, modes, suiteWorkspace }];
                      }),
                      ({ suiteDir, modes, suiteWorkspace }) => {
                          const ownerRef = `directory:${escapeGlob(root)}`;
                          return [
                              suiteDir,
                              {
                                  name: prepared.projectNames.get(suiteDir) ?? `${parsed.id}-tests`,
                                  implicitDependencies: [ownerRef],
                                  ...(platforms !== undefined && { metadata: { platforms } }),
                                  targets: suiteTargets({ executor: executor('test-host'), manifestFile: file, workspaceRoot: suiteWorkspace.root, packTarget, dependsOn: [{ projects: [ownerRef], target: packTarget }], testSupport, artifactsPath: options.artifactsPath, modes }),
                              },
                          ];
                      },
                  );
        return {
            projects: {
                [root]: {
                    name: projectName,
                    ...(platforms !== undefined && { metadata: { platforms } }),
                    ...(!isProbe && { release: { version: { versionActionsOptions: { manifest: manifest.file, storeUrl } } } }),
                    targets: extensionTargets,
                },
                ...externalSuites,
            },
            sources: Array.dedupe([
                escapeGlob(file),
                '**/uv.lock',
                escapeGlob(joinDir(root, PYPROJECT)),
                ...prepared.workspaces.lockRoots.map((lockRoot) => escapeGlob(joinDir(lockRoot, PYPROJECT))),
                globDir(root, '{case,ui,bench}_*.py'),
                ...candidateSuites.flatMap((suiteDir) => [globDir(suiteDir, '{case,ui,bench}_*.py'), escapeGlob(joinDir(suiteDir, PYPROJECT))]),
            ]),
            installed: prepared.installed,
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
