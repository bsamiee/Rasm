import { basename, join, posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { createPlugin } from '@rasm/nx/plugin';
import { Array, Cause, Effect, FileSystem, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { Chrome } from '#/manifest';

// --- [TYPES] ---------------------------------------------------------------------------

interface Prepared {
    readonly entries: ReadonlyMap<string, Result.Result<{ readonly file: string; readonly root: string; readonly storeFile: string | undefined } | undefined, Error>>;
    readonly requirements: readonly { readonly root: string; readonly projectName: string; readonly packageName: string | undefined; readonly names: readonly string[] }[];
}

// --- [MODELS] --------------------------------------------------------------------------

const Options = Schema.Struct({
    outputPath: Schema.optionalKey(Schema.NonEmptyString),
    credential: Schema.optionalKey(Schema.NonEmptyString),
    publisher: Schema.optionalKey(Schema.NonEmptyString),
    packTargetName: Schema.optionalKey(Schema.NonEmptyString),
    installTargetName: Schema.optionalKey(Schema.NonEmptyString),
    deployTargetName: Schema.optionalKey(Schema.NonEmptyString),
    dryRunTargetName: Schema.optionalKey(Schema.NonEmptyString),
    attachTargetName: Schema.optionalKey(Schema.NonEmptyString),
    cleanTargetName: Schema.optionalKey(Schema.NonEmptyString),
});

const RawJson = Schema.fromJsonString(Schema.Unknown);

const Dependencies = Schema.optionalKey(Schema.Record(Schema.String, Schema.String));

const PackageSummary = Schema.Struct({
    name: Schema.optionalKey(Schema.NonEmptyString),
    dependencies: Dependencies,
    devDependencies: Dependencies,
    optionalDependencies: Dependencies,
    peerDependencies: Dependencies,
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const inspectManifest = Effect.fnUntraced(function* (workspaceRoot: string, file: string) {
    const fs = yield* FileSystem.FileSystem;
    const text = yield* fs.readFileString(join(workspaceRoot, file));
    const parsed = yield* Schema.decodeEffect(RawJson)(text).pipe(Effect.mapError((cause) => new Cause.UnknownError(cause, `${file} does not decode`)));
    if (!Predicate.hasProperty(parsed, 'manifest_version') || parsed.manifest_version !== 3) {
        return;
    }
    yield* Chrome.decodeManifestValue(parsed, file);
    const root = posix.dirname(file);
    const storeFile = posix.join(root, Chrome.STORE_FILE);
    const storeText = yield* fs.readFileString(join(workspaceRoot, storeFile)).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.undefined));
    if (storeText !== undefined) {
        yield* Chrome.decodeStore(storeText, storeFile);
    }
    return { file, root, storeFile: storeText === undefined ? undefined : storeFile };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: `**/${Chrome.MANIFEST_FILE}`,
    options: Options,
    technology: 'chrome',
    versionActions: true,
    prepare: Effect.fnUntraced(function* (missed, _options, { workspaceRoot, isProject, multiGlob, readJson, readProjectName }) {
        const inspected = yield* Effect.forEach(missed, (file) => Effect.result(inspectManifest(workspaceRoot, file)).pipe(Effect.map((outcome) => [file, outcome] as const)), { concurrency: 'unbounded' });
        const hasChrome = inspected.some(([, outcome]) => Result.isSuccess(outcome) && outcome.success !== undefined);
        const [packageFiles = []] = hasChrome
            ? yield* Effect.tryPromise({
                  try: () => multiGlob(['**/package.json']),
                  catch: (cause) => new Cause.UnknownError(cause, 'Failed to glob workspace package.json files'),
              })
            : [];
        const requirements = packageFiles
            .filter((file) => isProject(posix.dirname(file)))
            .map((file) => {
                const root = posix.dirname(file);
                const { packageName, names } = Option.match(readJson(file, PackageSummary), {
                    onNone: () => ({ packageName: undefined, names: Array.empty<string>() }),
                    onSome: (pkg) => ({ packageName: pkg.name, names: Record.keys({ ...pkg.dependencies, ...pkg.devDependencies, ...pkg.optionalDependencies, ...pkg.peerDependencies }) }),
                });
                return { root, projectName: readProjectName(root), packageName, names };
            });
        return { entries: new Map(inspected), requirements } satisfies Prepared;
    }),
    nodes: (file, options, context, prepared: Prepared) => {
        const outcome = prepared.entries.get(file);
        if (outcome === undefined) {
            return;
        }
        if (Result.isFailure(outcome)) {
            return Effect.fail(outcome.failure);
        }
        const entry = outcome.success;
        if (entry === undefined) {
            return { sources: [escapeGlob(file)] };
        }
        const { root, storeFile } = entry;
        const folderName = root === '.' ? basename(context.workspaceRoot) : posix.basename(root);
        const archiveName = `${folderName}.zip`;
        const outputPath = context.resolveOutput(options.outputPath ?? '{projectRoot}', root, context.isProject(root) ? undefined : folderName);
        const packTargetName = context.targetName('pack');
        const deployTargetName = context.targetName('deploy');
        const credential = options.credential ?? Chrome.DEFAULT_CREDENTIAL;
        const publisher = options.publisher ?? Chrome.DEFAULT_PUBLISHER;
        const sourceInput = context.input(root);
        const packageName = prepared.requirements.find((member) => member.root === root)?.packageName;
        const dependents =
            packageName === undefined
                ? []
                : prepared.requirements
                      .filter((member) => member.root !== root && member.names.includes(packageName))
                      .map(Struct.get('projectName'))
                      .toSorted();
        const mediaDependsOn = dependents.length > 0 ? [{ projects: dependents, target: 'pack' }] : [];
        const versionActionsOptions = {
            ...(credential !== Chrome.DEFAULT_CREDENTIAL && { credential }),
            ...(publisher !== Chrome.DEFAULT_PUBLISHER && { publisher }),
        };
        const publishOptions = {
            ...versionActionsOptions,
            ...(deployTargetName !== 'deploy' && { deployTarget: deployTargetName }),
        };
        const targets = [
            {
                verb: 'pack',
                release: true,
                target: {
                    executor: context.nxExecutor('package'),
                    cache: true,
                    dependsOn: ['build'],
                    inputs: [sourceInput, `^${sourceInput}`, { dependentTasksOutputFiles: '**/*' }],
                    outputs: [posix.join('{workspaceRoot}', escapeGlob(outputPath), escapeGlob(archiveName))],
                    options: {
                        outputPath,
                        name: archiveName,
                    },
                    metadata: { description: 'Writes the Chrome extension ZIP archive from build outputs or project sources' },
                } satisfies TargetConfiguration,
            },
            {
                verb: 'attach',
                target: {
                    dependsOn: ['...', ...mediaDependsOn],
                    inputs: [{ dependentTasksOutputFiles: '**/[!.]*' }],
                } satisfies TargetConfiguration,
            },
            {
                verb: 'install',
                target: {
                    executor: context.executor('install'),
                    dependsOn: ['build'],
                    inputs: [{ dependentTasksOutputFiles: '**/*' }],
                    parallelism: false,
                    metadata: {
                        description: 'Installs the unpacked Chrome extension build into the running Chrome via chrome-devtools and reloads it',
                        help: { command: 'chrome-devtools --help', example: {} },
                    },
                } satisfies TargetConfiguration,
            },
            {
                verb: 'deploy',
                target: {
                    executor: context.executor('deploy'),
                    dependsOn: [packTargetName, ...mediaDependsOn],
                    inputs: [{ dependentTasksOutputFiles: '**/[!.]*' }],
                    parallelism: false,
                    metadata: {
                        description: 'Updates the Chrome Web Store Developer Dashboard item from store.json, PRIVACY.md, and store images, then submits for review',
                    },
                } satisfies TargetConfiguration,
            },
            {
                verb: 'dry-run',
                target: {
                    executor: context.executor('deploy'),
                    parallelism: false,
                    options: { dryRun: true, outputsOf: deployTargetName },
                    metadata: {
                        description: `Prints each change ${deployTargetName} makes over the packages and images on disk without running builds`,
                    },
                } satisfies TargetConfiguration,
            },
            {
                name: 'nx-release-publish',
                target: {
                    executor: context.executor('publish'),
                    dependsOn: [packTargetName],
                    inputs: [{ dependentTasksOutputFiles: '**/[!.]*.zip' }],
                    ...(Struct.keys(publishOptions).length > 0 && { options: publishOptions }),
                    metadata: {
                        description: 'Uploads the Chrome extension archive to the Chrome Web Store API and submits it for review',
                        help: { command: `${context.exec} nx run --help`, example: { options: { dryRun: true } } },
                    },
                } satisfies TargetConfiguration,
            },
        ];
        return {
            projects: {
                [root]: {
                    ...(!context.isProject(root) && { name: folderName }),
                    release: { version: { ...(Struct.keys(versionActionsOptions).length > 0 && { versionActionsOptions }) } },
                    targets,
                },
            },
            sources: Array.dedupe([escapeGlob(file), escapeGlob(storeFile ?? posix.join(root, Chrome.STORE_FILE)), escapeGlob(posix.join(root, 'package.json')), escapeGlob(posix.join(root, 'project.json')), ...(packageName === undefined ? [] : ['**/package.json'])]),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
