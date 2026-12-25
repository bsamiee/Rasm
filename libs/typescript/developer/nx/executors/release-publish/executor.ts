import { join } from 'node:path';
import { FsTree, quoteShellArg, runCommandsExecutor } from '@nx/devkit/internal';
import { Array, Cause, Config, Console, Effect, FileSystem, Option, Predicate, Record, Schema, SemVer, Struct } from 'effect';
import { DEFAULT_VERSION_ACTIONS_PATH } from 'nx/src/command-line/release/config/config';
import { createReleaseGraph } from 'nx/src/command-line/release/utils/release-graph';
import { packageRegistryView } from 'nx/src/utils/package-manager';
import { getPackageScope } from 'nx/src/utils/registry-config/index';
import { NxError } from '#/errors';
import { executor } from '#/executor';
import { readConfig } from '#/release/read-config';
import { tagAtHead } from '#/release/tag-at-head';

// --- [VALUES] --------------------------------------------------------------------------

const TOKEN = /\{args\.\w+\}/gv;

// --- [TYPES] ---------------------------------------------------------------------------

const CommandTemplate = Schema.Union([Schema.String, Schema.NonEmptyArray(Schema.String)]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeNpmManifest = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString, publishConfig: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) })));
const decodeNpmVersions = Schema.decodeEffect(Schema.fromJsonString(Schema.Union([Schema.String, Schema.Array(Schema.String)])));
const npmNotFound = Schema.decodeUnknownOption(Schema.Struct({ stdout: Schema.fromJsonString(Schema.Struct({ error: Schema.Struct({ code: Schema.Literal('E404') }) })) }));

const substitute =
    (values: Record.ReadonlyRecord<string, string>) =>
    (template: typeof CommandTemplate.Type): string =>
        Predicate.isString(template) ? template.replaceAll(TOKEN, (token) => Option.match(Record.get(values, token), { onNone: () => token, onSome: quoteShellArg })) : template.map((word) => quoteShellArg(word.replaceAll(TOKEN, (token) => Option.getOrElse(Record.get(values, token), () => token)))).join(' ');

const readNpmVersion = Effect.fnUntraced(function* (manifest: string, version: string, configured: Record.ReadonlyRecord<string, unknown>) {
    const fs = yield* FileSystem.FileSystem;
    const { name, publishConfig } = yield* fs.readFileString(manifest).pipe(Effect.flatMap(decodeNpmManifest));
    const scope = getPackageScope(name);
    const registryKey = scope === null ? 'registry' : `${scope}:registry`;
    const registry = Array.findFirst([publishConfig?.[registryKey], publishConfig?.['registry'], configured['registry']], Predicate.isString).pipe(
        Option.map((url) => `--${registryKey}=${url}`),
        Option.toArray,
    );
    return yield* Effect.tryPromise({ try: () => packageRegistryView(name, version, ['version', '--json', ...registry], { forceNpm: true }), catch: (cause) => new Cause.UnknownError(cause, `${name}@${version}: npm registry lookup failed`) }).pipe(
        Effect.flatMap((output) => (output.trim() === '' ? Effect.succeed([]) : decodeNpmVersions(output))),
        Effect.map((versions) => ({ currentVersion: Array.ensure(versions).find((candidate) => candidate === version) ?? null, logText: `npm registry for ${name}` })),
        Effect.catchIf(
            (error) => Predicate.isTagged(error, 'UnknownError') && Option.isSome(npmNotFound(error.cause)),
            () => Effect.succeed(null),
        ),
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const releasePublishExecutor = executor(
    Schema.Struct({
        dryRun: executor.dryRun.pipe(Schema.annotateEncoded({ description: 'Prints gate decisions and expanded commands and runs preview without requiring a tag or credentials, default from NX_DRY_RUN' })),
        commands: Schema.NonEmptyArray(CommandTemplate).annotate({ description: 'Shell strings or argv arrays run serially through nx:run-commands; tokens {args.file}, {args.version}, {args.tag}, {args.distTag}, and {args.scratch} substitute shell-quoted' }),
        preview: Schema.Array(CommandTemplate).annotate({ description: 'Shell strings or argv arrays run serially in dry-run mode' }).pipe(Schema.optionalKey),
        credentials: executor.withDefault(Schema.Array(Schema.String), [], 'Environment variables the commands read, a tagged project failing without them'),
        cwd: executor.cwd,
        env: executor.env,
    }).annotate({ hidden: true, description: 'Publishes release files after gating on HEAD tag, credentials, and registry version check, substituting shell-quoted tokens' }),
    function* ({ dryRun, commands, preview, credentials, cwd, env, __unparsed__ }, context) {
        const { files, project, projectGraph, root } = context;
        const [released, unset] = yield* Effect.all([tagAtHead(context, { dryRun }), Effect.filter(credentials, (name) => Config.NonEmptyString(name).pipe(Config.option, Effect.map(Option.isNone)))], { concurrency: 'unbounded' });
        const head = Option.getOrElse(released, () => ({ tag: '<tag>', extractedVersion: '<version>' }));
        yield* Array.match(unset, { onEmpty: () => Effect.void, onNonEmpty: (names) => (dryRun ? Console.log(`dry-run ${project.name}: ${names.join(', ')} not set`) : NxError.of({ _tag: 'Refused', detail: `${names.join(', ')} not set` }, project.name)) });
        const [fs, packed] = yield* Effect.all([FileSystem.FileSystem, files]);
        const distTag = SemVer.parse(head.extractedVersion).pipe(
            Option.getSuccess,
            Option.flatMap(({ prerelease }) => Array.head(prerelease)),
            Option.map(globalThis.String),
            Option.getOrElse(() => 'latest'),
        );
        const tree = new FsTree(root, false);
        const graph = yield* Option.isSome(released) && (project.data.release?.version?.versionActions !== undefined || tree.exists(join(project.data.root, 'package.json')))
            ? Effect.asSome(Effect.flatMap(readConfig(context), (nxReleaseConfig) => Effect.promise(() => createReleaseGraph({ tree, projectGraph, nxReleaseConfig, filters: { projects: [project.name] }, firstRelease: false, verbose: context.isVerbose, skipVersionResolution: true }))))
            : Effect.succeedNone;
        const targets = graph
            .pipe(
                Option.flatMapNullishOr(({ projectsToVersionActions }) => projectsToVersionActions.get(project.name)),
                Option.toArray,
            )
            .flatMap((actions) => Array.match(packed, { onEmpty: (): readonly { readonly actions: typeof actions; readonly file: string | undefined }[] => [{ actions, file: undefined }], onNonEmpty: Array.map((file) => ({ actions, file })) }));
        const readings = yield* Effect.forEach(
            targets,
            ({ actions, file }) => {
                const meta = actions.finalConfigForProject.currentVersionResolverMetadata ?? {};
                const lookup =
                    (project.data.release?.version?.versionActions ?? actions.releaseGroup.version.versionActions) === DEFAULT_VERSION_ACTIONS_PATH
                        ? readNpmVersion(join(root, project.data.root, 'package.json'), head.extractedVersion, meta)
                        : Effect.promise(() => actions.readCurrentVersionFromRegistry(tree, { ...meta, ...(file !== undefined && { file }), tag: distTag }));
                return Effect.map(lookup, (registryVersion) => ({ file, registryVersion }));
            },
            { concurrency: 'unbounded' },
        );
        const published = readings.filter(({ registryVersion }) => registryVersion?.currentVersion === head.extractedVersion);
        yield* Effect.forEach(published, ({ file, registryVersion }) => Console.log(`skipped ${file ?? project.name}: registry already holds ${head.extractedVersion} (${registryVersion?.logText ?? ''})`), { discard: true });
        yield* published.length < readings.length || Array.isReadonlyArrayEmpty(readings) ? Effect.void : Cause.done(`skipped ${project.name}: all release files already published at ${head.extractedVersion}`);
        const unpublished = packed.filter((file) => !published.some((reading) => reading.file === file));
        const tokens = { '{args.version}': head.extractedVersion, '{args.tag}': head.tag, '{args.distTag}': distTag, '{args.scratch}': yield* fs.makeTempDirectoryScoped() };
        const readsFile = (template: typeof CommandTemplate.Type) => Array.ensure(template).some((word) => word.includes('{args.file}'));
        yield* packed.length === 0 && (commands.some(readsFile) || (dryRun && preview?.some(readsFile) === true)) ? NxError.of({ _tag: 'Missing', expected: 'packed release files' }, project.name) : Effect.void;
        const expand = (templates: readonly (typeof CommandTemplate.Type)[]) => templates.flatMap((t) => (readsFile(t) ? unpublished.map((file) => substitute({ ...tokens, '{args.file}': file })(t)) : [substitute(tokens)(t)]));
        yield* Effect.forEach(dryRun ? expand(commands) : [], (line) => Console.log(`would run: ${line}`), { discard: true });
        const failed = NxError.from({ _tag: 'Refused', detail: 'release publish command failed' }, project.name);
        yield* Effect.tryPromise({ try: () => runCommandsExecutor({ commands: expand(dryRun ? (preview ?? []) : commands), cwd, ...(env !== undefined && { env: { ...env } }), parallel: false, __unparsed__: [...__unparsed__] }, context), catch: failed }).pipe(Effect.filterOrFail(Struct.get('success'), failed));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { releasePublishExecutor };
