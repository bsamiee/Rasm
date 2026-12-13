import { join } from 'node:path';
import { FsTree, quoteShellArg, runCommandsExecutor } from '@nx/devkit/internal';
import { Array, Cause, Config, Console, Effect, FileSystem, Option, Predicate, Record, Result, Schema, SemVer, Struct } from 'effect';
import { DEFAULT_VERSION_ACTIONS_PATH } from 'nx/src/command-line/release/config/config';
import { createReleaseGraph } from 'nx/src/command-line/release/utils/release-graph';
import { packageRegistryView } from 'nx/src/utils/package-manager';
import { getPackageScope } from 'nx/src/utils/registry-config/index';
import { NxError } from '#/errors';
import { executor } from '#/executor';
import { Release } from '#/release';

// --- [MODELS] --------------------------------------------------------------------------

const decodeNpmManifest = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString, publishConfig: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) })));
const decodeNpmVersions = Schema.decodeEffect(Schema.fromJsonString(Schema.Union([Schema.String, Schema.Array(Schema.String)])));
const npmNotFound = Schema.decodeUnknownOption(Schema.Struct({ stdout: Schema.fromJsonString(Schema.Struct({ error: Schema.Struct({ code: Schema.Literal('E404') }) })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const substitute = (values: Record.ReadonlyRecord<string, string>) => (template: string) => template.replaceAll(/\{args\.\w+\}/gu, (token) => Option.match(Record.get(values, token), { onNone: () => token, onSome: quoteShellArg }));

const readNpmVersion = Effect.fnUntraced(function* (manifest: string, version: string, configured: Record.ReadonlyRecord<string, unknown>) {
    const fs = yield* FileSystem.FileSystem;
    const { name, publishConfig } = yield* fs.readFileString(manifest).pipe(Effect.flatMap(decodeNpmManifest));
    const registryKey = Option.fromNullishOr(getPackageScope(name)).pipe(
        Option.map((scope) => `${scope}:registry`),
        Option.getOrElse(() => 'registry'),
    );
    const registry = Array.findFirst([publishConfig?.[registryKey], publishConfig?.['registry'], configured['registry']], Predicate.isString).pipe(
        Option.map((url) => `--${registryKey}=${url}`),
        Option.toArray,
    );
    return yield* Effect.tryPromise({
        try: () => packageRegistryView(name, version, ['version', '--json', ...registry], { forceNpm: true }),
        catch: (cause) => new Cause.UnknownError(cause, `${name}@${version}: npm registry lookup failed`),
    }).pipe(
        Effect.flatMap(decodeNpmVersions),
        Effect.map((versions) => ({ currentVersion: Array.ensure(versions).find((found) => found === version) ?? null, logText: `npm registry for ${name}` })),
        Effect.catchIf(
            (error) => Predicate.isTagged(error, 'UnknownError') && Option.isSome(npmNotFound(error.cause)),
            () => Effect.succeed(null),
        ),
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const releasePublish = executor(
    Schema.Struct({
        dryRun: executor.dryRun.annotate({ description: 'Prints gate decisions and expanded commands and runs preview without requiring a tag or credentials, default from NX_DRY_RUN' }),
        commands: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Shell commands run serially through nx:run-commands; tokens {args.file}, {args.version}, {args.tag}, {args.distTag}, and {args.scratch} substitute shell-quoted' }),
        preview: Schema.Array(Schema.String).annotate({ description: 'Shell commands run serially in dry-run mode' }).pipe(Schema.optionalKey),
        credentials: executor.defaulted(Schema.Array(Schema.String), [], 'Environment variables that must all be set and non-empty to publish, unset or empty skipping the publish'),
        cwd: executor.cwd,
        env: executor.env,
    }).annotate({
        hidden: true,
        description: 'Publishes release files after gating on HEAD tag, credentials, and registry version check, substituting shell-quoted tokens',
    }),
    function* ({ dryRun, commands, preview, credentials, cwd, env, __unparsed__ }, context) {
        const { files, project, projectGraph, root } = context;
        const [released, missing] = yield* Effect.all([Release.tag(context), Effect.filter(credentials, (name) => Config.NonEmptyString(name).pipe(Config.option, Effect.map(Option.isNone)))], { concurrency: 'unbounded' });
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
        const graph = yield* Option.isSome(released) && (project.data.release?.version?.versionActions !== undefined || tree.exists(join(project.data.root, 'package.json')))
            ? Effect.asSome(Release.config(context).pipe(Effect.flatMap((nxReleaseConfig) => Effect.promise(() => createReleaseGraph({ tree, projectGraph, nxReleaseConfig, filters: { projects: [project.name] }, firstRelease: false, verbose: context.isVerbose, skipVersionResolution: true })))))
            : Effect.succeedNone;
        const readings = yield* Effect.forEach(
            graph.pipe(
                Option.flatMapNullishOr(({ projectsToVersionActions }) => projectsToVersionActions.get(project.name)),
                Option.toArray,
                Array.flatMap((actions) => Array.match(packed, { onEmpty: () => [{ actions, file: undefined }], onNonEmpty: Array.map((file) => ({ actions, file })) })),
            ),
            Effect.fnUntraced(function* ({ actions, file }) {
                const { currentVersionResolverMetadata = {} } = actions.finalConfigForProject;
                const found = yield* (project.data.release?.version?.versionActions ?? actions.releaseGroup.version.versionActions) === DEFAULT_VERSION_ACTIONS_PATH
                    ? readNpmVersion(join(root, project.data.root, 'package.json'), head.extractedVersion, currentVersionResolverMetadata)
                    : Effect.promise(() => actions.readCurrentVersionFromRegistry(tree, { ...currentVersionResolverMetadata, ...(file !== undefined && { file }), tag: distTag }));
                return { file, found };
            }),
            { concurrency: 'unbounded' },
        );
        const published = readings.filter(({ found }) => found?.currentVersion === head.extractedVersion);
        yield* Effect.forEach(published, ({ file, found }) => Console.log(`skipped ${file ?? project.name}: registry already holds ${head.extractedVersion} (${found?.logText ?? ''})`), { discard: true });
        yield* Effect.fromResult(
            Result.liftPredicate(
                published,
                (held) => held.length < readings.length || Array.isReadonlyArrayEmpty(readings),
                () => Cause.Done(`skipped ${project.name}: all release files already published at ${head.extractedVersion}`),
            ),
        );
        const unpublished = packed.filter((file) => !published.some((reading) => reading.file === file));
        const tokens = { '{args.version}': head.extractedVersion, '{args.tag}': head.tag, '{args.distTag}': distTag, '{args.scratch}': yield* fs.makeTempDirectoryScoped() };
        const expand = (templates: readonly string[]) => templates.flatMap((template) => (template.includes('{args.file}') ? unpublished.map((file) => substitute({ ...tokens, '{args.file}': file })(template)) : [substitute(tokens)(template)]));
        yield* Effect.forEach(dryRun ? expand(commands) : [], (line) => Console.log(`would run: ${line}`), { discard: true });
        yield* Effect.tryPromise({
            try: () => runCommandsExecutor({ commands: expand(dryRun ? (preview ?? []) : commands), cwd, ...(env !== undefined && { env: { ...env } }), parallel: false, __unparsed__: [...__unparsed__] }, context),
            catch: NxError.from({ _tag: 'Refused', detail: 'release publish command failed' }, project.name),
        }).pipe(Effect.filterOrFail(Struct.get('success'), () => NxError.of({ _tag: 'Refused', detail: 'release publish command failed' }, project.name)));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { releasePublish };
