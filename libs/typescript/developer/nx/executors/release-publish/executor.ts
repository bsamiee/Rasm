import { join } from 'node:path';
import { FsTree, quoteShellArg, runCommandsExecutor } from '@nx/devkit/internal';
import { Array, Cause, Config, Console, Effect, FileSystem, Option, Record, Schema, SemVer, Struct } from 'effect';
import { NxError } from '#/errors';
import { executor } from '#/executor';
import { releaseTag } from '#/release-tag';

// --- [OPERATIONS] ----------------------------------------------------------------------

const substitute = (values: Record.ReadonlyRecord<string, string>) => (template: string) => template.replaceAll(/\{args\.\w+\}/gu, (token) => Option.match(Record.get(values, token), { onNone: () => token, onSome: quoteShellArg }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const releasePublish = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Prints gate decisions and expanded commands and runs preview without requiring a tag or credentials, default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
        commands: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Shell commands run serially through nx:run-commands; tokens {args.file}, {args.version}, {args.tag}, {args.distTag}, and {args.scratch} substitute shell-quoted' }),
        preview: Schema.Array(Schema.String).annotate({ description: 'Shell commands run serially in dry-run mode' }).pipe(Schema.optionalKey),
        credentials: Schema.Array(Schema.String)
            .annotate({ description: 'Environment variables that must all be set and non-empty to publish, unset or empty skipping the publish', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        cwd: Schema.String.annotate({ description: 'Working directory relative to the workspace root', default: '.' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed('.'))),
        env: Schema.Record(Schema.String, Schema.String).annotate({ description: 'Environment variables supplied to the commands' }).pipe(Schema.optionalKey),
    }).annotate({
        hidden: true,
        description: 'Publishes release files after gating on HEAD tag, credentials, and registry version check, substituting shell-quoted tokens',
    }),
    function* ({ dryRun, commands, preview, credentials, cwd, env, __unparsed__ }, context) {
        const { files, project, projectGraph, root } = context;
        const [released, missing] = yield* Effect.all([releaseTag(context), Effect.filter(credentials, (name) => Config.NonEmptyString(name).pipe(Config.option, Effect.map(Option.isNone)))], { concurrency: 'unbounded' });
        const blocked = [...(Option.isNone(released) ? ['no tag at HEAD'] : []), ...(Array.isReadonlyArrayNonEmpty(missing) ? [`${missing.join(', ')} not set`] : [])];
        yield* Effect.forEach(blocked, (reason) => (dryRun ? Console.log(`dry-run ${project.name}: ${reason}`) : Cause.done(`skipped ${project.name}: ${reason}`)), { discard: true });
        const [fs, packed] = yield* Effect.all([FileSystem.FileSystem, files]);
        const head = Option.getOrElse(released, () => ({ tag: '<tag>', extractedVersion: '<version>' }));
        const distTag = SemVer.parse(head.extractedVersion).pipe(
            Option.getSuccess,
            Option.flatMap(({ prerelease }) => Array.head(prerelease)),
            Option.map(globalThis.String),
            Option.getOrElse(() => 'latest'),
        );
        const tree = new FsTree(root, false);
        const graph = yield* Effect.when(
            Effect.all([releaseTag.config(context), Effect.tryPromise({ try: () => import('nx/src/command-line/release/utils/release-graph'), catch: NxError.of({ _tag: 'Failed' }, 'nx release graph module') })], { concurrency: 'unbounded' }).pipe(
                Effect.flatMap(([nxReleaseConfig, { createReleaseGraph }]) =>
                    Effect.tryPromise({
                        try: () => createReleaseGraph({ tree, projectGraph, nxReleaseConfig, filters: { projects: [project.name] }, firstRelease: false, verbose: context.isVerbose, skipVersionResolution: true }),
                        catch: NxError.of({ _tag: 'Failed' }, `nx release graph of ${project.name}`),
                    }),
                ),
            ),
            Effect.succeed(Option.isSome(released) && (project.data.release?.version?.versionActions !== undefined || tree.exists(join(project.data.root, 'package.json')))),
        );
        const configured = graph.pipe(
            Option.flatMapNullishOr(({ finalConfigsByProject }) => finalConfigsByProject.get(project.name)?.currentVersionResolverMetadata),
            Option.getOrElse(Record.empty<string, unknown>),
        );
        const readings = yield* Effect.forEach(
            graph.pipe(
                Option.flatMapNullishOr(({ projectsToVersionActions }) => projectsToVersionActions.get(project.name)),
                Option.toArray,
                Array.flatMap((actions) => Array.match(packed, { onEmpty: () => [{ actions, file: undefined }], onNonEmpty: Array.map((file) => ({ actions, file })) })),
            ),
            ({ actions, file }) =>
                Effect.tryPromise({
                    try: () => actions.readCurrentVersionFromRegistry(tree, { ...configured, ...(file !== undefined && { file }), tag: distTag }),
                    catch: NxError.of({ _tag: 'Failed' }, `registry version of ${file ?? project.name}`),
                }).pipe(Effect.map((found) => ({ file, found }))),
            { concurrency: 'unbounded' },
        );
        const published = readings.filter(({ found }) => found?.currentVersion === head.extractedVersion);
        yield* Effect.forEach(published, ({ file, found }) => Console.log(`skipped ${file ?? project.name}: registry already holds ${head.extractedVersion} (${found?.logText ?? ''})`), { discard: true });
        yield* Effect.when(Cause.done(`skipped ${project.name}: all release files already published at ${head.extractedVersion}`), Effect.succeed(Array.isReadonlyArrayNonEmpty(readings) && published.length === readings.length));
        const unpublished = packed.filter((file) => !published.some((reading) => reading.file === file));
        const tokens = { '{args.version}': head.extractedVersion, '{args.tag}': head.tag, '{args.distTag}': distTag, '{args.scratch}': yield* fs.makeTempDirectoryScoped() };
        const expand = (templates: readonly string[]) => templates.flatMap((template) => (template.includes('{args.file}') ? unpublished.map((file) => substitute({ ...tokens, '{args.file}': file })(template)) : [substitute(tokens)(template)]));
        yield* Effect.when(
            Effect.forEach(expand(commands), (line) => Console.log(`would run: ${line}`), { discard: true }),
            Effect.succeed(dryRun),
        );
        return yield* Array.match(expand(dryRun ? (preview ?? []) : commands), {
            onEmpty: () => Effect.succeed(true),
            onNonEmpty: (list) =>
                Effect.tryPromise({
                    try: () => runCommandsExecutor({ commands: list, cwd, ...(env !== undefined && { env: { ...env } }), parallel: false, __unparsed__: [...__unparsed__] }, context),
                    catch: NxError.of({ _tag: 'Failed' }, `release commands of ${project.name}`),
                }).pipe(Effect.map(Struct.get('success'))),
        });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { releasePublish };
