import { basename, join, posix } from 'node:path';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { createPlugin } from '@rasm/nx/plugin';
import { Array, Effect, FileSystem, Option, Record, Result, Schema, Struct } from 'effect';
import { ChromeError } from '#/errors';
import { Listing } from '#/listing';
import { Manifest } from '#/manifest';

// --- [MODELS] --------------------------------------------------------------------------

const Inspected = Schema.fromJsonString(Schema.Union([Manifest, Schema.Struct({ manifest_version: Schema.optionalKey(Schema.Unknown.check(Schema.makeFilter((version) => version !== 3))) })]));

const PackageSummary = Schema.Struct({ name: Schema.optionalKey(Schema.NonEmptyString), ...Struct.Record(['dependencies', 'devDependencies', 'optionalDependencies', 'peerDependencies'], Schema.Record(Schema.String, Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})))) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = createPlugin({
    module: import.meta.url,
    glob: `**/${Manifest.file}`,
    options: Schema.Struct({
        outputPath: Schema.NonEmptyString.pipe(Schema.withDecodingDefaultKey(Effect.succeed('{projectRoot}'))),
        ...Struct.Record(['credential', 'publisher', 'packTargetName', 'installTargetName', 'deployTargetName', 'dryRunTargetName', 'attachTargetName', 'cleanTargetName'], Schema.optionalKey(Schema.NonEmptyString)),
    }),
    technology: 'chrome',
    versionActions: true,
    nodes: Effect.fnUntraced(function* (missed, context) {
        const { workspaceRoot, isProject, glob, readJson, readProjectName } = context;
        const entries = new Map(
            yield* Effect.forEach(
                missed,
                Effect.fnUntraced(
                    function* (file) {
                        const fs = yield* FileSystem.FileSystem;
                        const decoded = yield* Effect.flatMap(fs.readFileString(join(workspaceRoot, file)), (text) => Effect.mapError(Schema.decodeEffect(Inspected)(text), ChromeError.of({ _tag: 'Undecodable' }, file)));
                        const manifest = Option.liftPredicate(decoded, Schema.is(Manifest));
                        const listing = posix.join(posix.dirname(file), Listing.file);
                        yield* Effect.when(
                            fs.readFileString(join(workspaceRoot, listing)).pipe(
                                Effect.flatMap((text) => Listing.decode(text, listing)),
                                Effect.catchReason('PlatformError', 'NotFound', () => Effect.void),
                            ),
                            Effect.succeed(Option.isSome(manifest)),
                        );
                        return Option.as(manifest, posix.dirname(file));
                    },
                    (effect, file) =>
                        effect.pipe(
                            Effect.result,
                            Effect.map((outcome) => [file, outcome] as const),
                        ),
                ),
                { concurrency: 'unbounded' },
            ),
        );
        const packageFiles = yield* Effect.when(glob(['**/package.json']), Effect.succeed(entries.values().some((outcome) => Result.isSuccess(outcome) && Option.isSome(outcome.success))));
        const requirements = packageFiles
            .pipe(Option.flatMap(Array.head), Option.getOrElse(Array.empty))
            .map((file) => posix.dirname(file))
            .filter(isProject)
            .map((root) => {
                const summary = readJson(posix.join(root, 'package.json'), PackageSummary);
                return {
                    root,
                    projectName: readProjectName(root),
                    packageName: summary.pipe(Option.flatMapNullishOr(Struct.get('name')), Option.getOrUndefined),
                    names: Option.match(summary, { onNone: Array.empty, onSome: (manifest) => Record.values(Struct.omit(manifest, ['name'])).flatMap(Record.keys) }),
                };
            });
        return (file: string) =>
            Effect.fromNullishOr(entries.get(file)).pipe(
                Effect.flatMap(Effect.fromResult),
                Effect.map(
                    Option.match({
                        onNone: () => ({ sources: [escapeGlob(file)] }),
                        onSome: (root) => {
                            const folderName = root === '.' ? basename(context.workspaceRoot) : posix.basename(root);
                            const archiveName = `${folderName}.zip`;
                            const outputPath = context.resolveOutput(context.options.outputPath, root, context.isProject(root) ? undefined : folderName);
                            const [packTargetName, deployTargetName] = [context.targetName('pack'), context.targetName('deploy')];
                            const versionActionsOptions = Struct.pick(context.options, ['credential', 'publisher']);
                            const sourceInput = context.input(root);
                            const packageName = requirements.find((member) => member.root === root)?.packageName;
                            const dependents = requirements
                                .filter((member) => member.root !== root && Array.contains(member.names, packageName))
                                .map(Struct.get('projectName'))
                                .toSorted();
                            const mediaDependsOn = Array.isReadonlyArrayNonEmpty(dependents) ? [{ projects: dependents, target: 'pack' }] : [];
                            return {
                                projects: {
                                    [root]: {
                                        ...(!context.isProject(root) && { name: folderName }),
                                        release: { version: { versionActionsOptions } },
                                        targets: [
                                            {
                                                verb: 'pack',
                                                release: true,
                                                target: {
                                                    executor: context.nxExecutor('package'),
                                                    cache: true,
                                                    dependsOn: ['build'],
                                                    inputs: [sourceInput, `^${sourceInput}`, { dependentTasksOutputFiles: '**/*' }],
                                                    outputs: [posix.join('{workspaceRoot}', escapeGlob(outputPath), escapeGlob(archiveName))],
                                                    options: { outputPath, name: archiveName },
                                                    metadata: { description: 'Writes the Chrome extension ZIP archive from build outputs or project sources' },
                                                } satisfies TargetConfiguration,
                                            },
                                            {
                                                verb: 'attach',
                                                target: { dependsOn: ['...', ...mediaDependsOn], inputs: [{ dependentTasksOutputFiles: '**/[!.]*' }] } satisfies TargetConfiguration,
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
                                                    metadata: { description: 'Updates the Chrome Web Store Developer Dashboard item from store.json, PRIVACY.md, and store images, then submits for review' },
                                                } satisfies TargetConfiguration,
                                            },
                                            {
                                                verb: 'dry-run',
                                                target: {
                                                    executor: context.executor('deploy'),
                                                    parallelism: false,
                                                    options: { dryRun: true, outputsOf: deployTargetName },
                                                    metadata: { description: `Prints each change ${deployTargetName} makes over the packages and images on disk without running builds` },
                                                } satisfies TargetConfiguration,
                                            },
                                            {
                                                name: 'nx-release-publish',
                                                target: {
                                                    executor: context.executor('publish'),
                                                    dependsOn: [packTargetName],
                                                    inputs: [{ dependentTasksOutputFiles: '**/[!.]*.zip' }],
                                                    options: { ...versionActionsOptions, deployTarget: deployTargetName },
                                                    metadata: {
                                                        description: 'Uploads the Chrome extension archive to the Chrome Web Store API and submits it for review',
                                                        help: { command: `${context.exec()} nx run --help`, example: { options: { dryRun: true } } },
                                                    },
                                                } satisfies TargetConfiguration,
                                            },
                                        ],
                                    },
                                },
                                sources: [escapeGlob(file), ...[Listing.file, 'package.json', 'project.json'].map((name) => escapeGlob(posix.join(root, name))), ...Array.fromNullishOr(packageName).map(() => '**/package.json')],
                            };
                        },
                    }),
                ),
            );
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
