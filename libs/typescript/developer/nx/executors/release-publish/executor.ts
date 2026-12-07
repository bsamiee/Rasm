import { join } from 'node:path';
import type { ExecutorContext, ProjectGraphProjectNode } from '@nx/devkit';
import { FsTree, quoteShellArg, runCommandsExecutor } from '@nx/devkit/internal';
import { Array, Cause, Config, Console, Effect, FileSystem, Option, Record, Schema, SemVer, Struct } from 'effect';
import type { VersionActions } from 'nx/release';
import { executor } from '#/executor';
import { releaseTag } from '#/release-tag';

// --- [TYPES] ---------------------------------------------------------------------------

interface RegistryCheckContext {
    readonly tree: FsTree;
    readonly actions: VersionActions;
    readonly configured: Record.ReadonlyRecord<string, unknown>;
    readonly projectName: string;
    readonly version: string;
    readonly distTag: string;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILE_TOKEN = '{args.file}';

// --- [OPERATIONS] ----------------------------------------------------------------------

const deriveDistTag = (version: string): string =>
    SemVer.parse(version).pipe(
        Option.getSuccess,
        Option.flatMap(({ prerelease }) => Array.head(prerelease)),
        Option.map(globalThis.String),
        Option.getOrElse(() => 'latest'),
    );

const substituteTokens = (command: string, tokens: Record.ReadonlyRecord<string, string>): string => Record.toEntries(tokens).reduce((text, [token, value]) => text.replaceAll(token, quoteShellArg(value)), command);

const expandCommands = (templates: readonly string[], unpublished: readonly string[], baseTokens: Record.ReadonlyRecord<string, string>): readonly string[] =>
    templates.flatMap((template) => (template.includes(FILE_TOKEN) ? unpublished.map((file) => substituteTokens(template, { ...baseTokens, [FILE_TOKEN]: file })) : [substituteTokens(template, baseTokens)]));

const filterPublishedFiles = Effect.fnUntraced(function* ({ tree, actions, configured, projectName, version, distTag }: RegistryCheckContext, files: Array.NonEmptyReadonlyArray<string>) {
    const checks = yield* Effect.forEach(
        files,
        (file) =>
            Effect.tryPromise({
                try: () => actions.readCurrentVersionFromRegistry(tree, { ...configured, file, tag: distTag }),
                catch: (cause) => new Cause.UnknownError(cause, `Failed to read registry version for ${file}`),
            }).pipe(Effect.map((found) => ({ file, found }))),
        { concurrency: 'unbounded' },
    );
    yield* Effect.forEach(
        checks.filter(({ found }) => found?.currentVersion === version),
        ({ file, found }) => Console.log(`skipped ${file}: registry already holds ${version} (${found?.logText ?? ''})`),
        { discard: true },
    );
    const remaining = checks.filter(({ found }) => found?.currentVersion !== version).map(Struct.get('file'));
    return remaining.length === 0 ? yield* Cause.done(`skipped ${projectName}: all release files already published at ${version}`) : remaining;
});

const checkVersionActionsRegistry = (check: RegistryCheckContext, packed: readonly string[]) =>
    Array.match(packed, {
        onEmpty: () =>
            Effect.tryPromise({
                try: () => check.actions.readCurrentVersionFromRegistry(check.tree, { ...check.configured, tag: check.distTag }),
                catch: (cause) => new Cause.UnknownError(cause, `Failed to read registry version for ${check.projectName}`),
            }).pipe(Effect.flatMap((found) => (found?.currentVersion === check.version ? Cause.done(`skipped ${check.projectName}: registry already holds ${check.version} (${found.logText})`) : Effect.succeed(packed)))),
        onNonEmpty: (files) => filterPublishedFiles(check, files),
    });

const queryReleaseGraph = Effect.fnUntraced(function* (tree: FsTree, context: ExecutorContext & { readonly project: ProjectGraphProjectNode }, packed: readonly string[], version: string, distTag: string) {
    const { project, projectGraph } = context;
    const [nxReleaseConfig, { createReleaseGraph }] = yield* Effect.all(
        [
            releaseTag.config(context),
            Effect.tryPromise({
                try: () => import('nx/src/command-line/release/utils/release-graph'),
                catch: (cause) => new Cause.UnknownError(cause, 'Failed to load Nx release graph module'),
            }),
        ],
        { concurrency: 'unbounded' },
    );
    const releaseGraph = yield* Effect.tryPromise({
        try: () => createReleaseGraph({ tree, projectGraph, nxReleaseConfig, filters: { projects: [project.name] }, firstRelease: false, verbose: context.isVerbose, skipVersionResolution: true }),
        catch: (cause) => new Cause.UnknownError(cause, `Failed to build Nx release graph for ${project.name}`),
    });
    const configured = releaseGraph.finalConfigsByProject.get(project.name)?.currentVersionResolverMetadata ?? {};
    return yield* Option.match(Option.fromUndefinedOr(releaseGraph.projectsToVersionActions.get(project.name)), {
        onNone: () => Effect.succeed(packed),
        onSome: (actions) => checkVersionActionsRegistry({ tree, actions, configured, projectName: project.name, version, distTag }, packed),
    });
});

const filterUnpublished = (context: ExecutorContext & { readonly project: ProjectGraphProjectNode }, packed: readonly string[], version: string, distTag: string) => {
    const tree = new FsTree(context.root, false);
    return context.project.data.release?.version?.versionActions === undefined && !tree.exists(join(context.project.data.root, 'package.json')) ? Effect.succeed(packed) : queryReleaseGraph(tree, context, packed, version, distTag);
};

const runDryPreview = Effect.fnUntraced(function* (expanded: readonly string[], preview: readonly string[] | undefined, unpublished: readonly string[], baseTokens: Record.ReadonlyRecord<string, string>, executeCommands: (list: readonly string[], label: string) => Effect.Effect<boolean, Cause.UnknownError>) {
    yield* Effect.forEach(expanded, (cmd) => Console.log(`would run: ${cmd}`), { discard: true });
    return preview !== undefined && preview.length > 0 ? yield* executeCommands(expandCommands(preview, unpublished, baseTokens), 'Preview') : true;
});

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
    function* ({ dryRun, commands, preview, credentials, cwd, env, __unparsed__: words }, context) {
        const { files, project } = context;
        const reportBlocked = (reason: string) => (dryRun ? Console.log(`dry-run ${project.name}: ${reason}`) : Cause.done(`skipped ${project.name}: ${reason}`));
        const gate = (blocked: boolean, reason: string) => (blocked ? reportBlocked(reason) : Effect.void);
        const [released, missing] = yield* Effect.all([releaseTag(context), Effect.filter(credentials, (name) => Config.option(Config.NonEmptyString(name)).pipe(Effect.map(Option.isNone)))], { concurrency: 'unbounded' });
        yield* gate(Option.isNone(released), 'no tag at HEAD');
        yield* gate(missing.length > 0, `${missing.join(', ')} not set`);
        const packed = yield* files;
        const { tag, version, distTag, unpublished } = yield* Option.match(released, {
            onNone: () => Effect.succeed({ tag: '<tag>', version: '<version>', distTag: 'latest', unpublished: packed }),
            onSome: ({ tag: headTag, extractedVersion }) => {
                const dist = deriveDistTag(extractedVersion);
                return Effect.map(filterUnpublished(context, packed, extractedVersion, dist), (remaining) => ({ tag: headTag, version: extractedVersion, distTag: dist, unpublished: remaining }));
            },
        });
        const fs = yield* FileSystem.FileSystem;
        const baseTokens = { '{args.version}': version, '{args.tag}': tag, '{args.distTag}': distTag, '{args.scratch}': yield* fs.makeTempDirectoryScoped() } as const;
        const expanded = expandCommands(commands, unpublished, baseTokens);
        const executeCommands = (list: readonly string[], label: string) =>
            list.length === 0
                ? Effect.succeed(true)
                : Effect.tryPromise({
                      try: () => runCommandsExecutor({ commands: [...list], cwd, ...(env !== undefined && { env: { ...env } }), parallel: false, __unparsed__: [...words] }, context),
                      catch: (cause) => new Cause.UnknownError(cause, `${label} command failed for ${project.name}`),
                  }).pipe(Effect.map(Struct.get('success')));
        return yield* dryRun ? runDryPreview(expanded, preview, unpublished, baseTokens, executeCommands) : executeCommands(expanded, 'Publish');
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { releasePublish };
