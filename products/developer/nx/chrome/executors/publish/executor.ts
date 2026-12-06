import { join, posix } from 'node:path';
import type { ExecutorContext } from '@nx/devkit';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/run';
import { Array, Cause, Config, Console, Effect, FileSystem, Option, Predicate, Record, Schedule, Schema, String, Struct } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { Chrome } from '#/manifest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readReleaseTag = Effect.fnUntraced(function* ({ nxJsonConfiguration, projectGraph, projectName, root }: ExecutorContext) {
    const project = yield* Effect.fromNullishOr(projectName);
    const [{ createNxReleaseConfig }, { getLatestGitTagForPattern, sanitizeProjectNameForGitTag }, { stdout }] = yield* Effect.all(
        [
            Effect.tryPromise({ try: () => import('nx/src/command-line/release/config/config'), catch: (cause) => new Cause.UnknownError(cause, 'Failed to load Nx release config module') }),
            Effect.tryPromise({ try: () => import('nx/src/command-line/release/utils/git'), catch: (cause) => new Cause.UnknownError(cause, 'Failed to load Nx release git module') }),
            run(['git', '-c', 'versionsort.suffix=-', 'tag', '--sort=-v:refname', '--points-at', 'HEAD'], { cwd: root }),
        ],
        { concurrency: 'unbounded' },
    );
    const { error, nxReleaseConfig } = yield* Effect.tryPromise({
        try: () => createNxReleaseConfig(projectGraph, {}, nxJsonConfiguration.release),
        catch: (cause) => new Cause.UnknownError(cause, 'Failed to resolve nx.json release configuration'),
    });
    if (error !== null) {
        return yield* new Cause.UnknownError(error, `nx.json release: ${error.code}`);
    }
    const tags = stdout.split('\n').filter(String.isNonEmpty);
    const sanitized = sanitizeProjectNameForGitTag(project);
    const reads = Record.toEntries(nxReleaseConfig.groups)
        .filter(([, { projects }]) => projects.includes(project))
        .map(([releaseGroupName, { releaseTag }]) =>
            Effect.tryPromise({
                try: () => getLatestGitTagForPattern(releaseTag.pattern, { projectName: sanitized, releaseGroupName }, () => Promise.resolve(tags), releaseTag),
                catch: (cause) => new Cause.UnknownError(cause, `Failed to read release tags of group ${releaseGroupName}`),
            }),
        );
    return Array.findFirst(yield* Effect.all(reads, { concurrency: 'unbounded' }), Predicate.isNotNull);
});

const publishArchive = Effect.fnUntraced(function* (archive: string, projectDir: string, deployTarget: string, token: Option.Option<string>, publisher: Option.Option<string>, dryRun: boolean) {
    const fs = yield* FileSystem.FileSystem;
    const storeFile = join(projectDir, Chrome.STORE_FILE);
    const storeText = yield* fs.readFileString(storeFile).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.undefined));
    if (storeText === undefined) {
        return yield* Console.log(`skipped ${archive} for ${Chrome.DASHBOARD}: ${storeFile} does not exist, which ${deployTarget} requires`);
    }
    const { item } = yield* Chrome.decodeStore(storeText, storeFile);
    if (item === undefined) {
        return yield* Console.log(`skipped ${archive} for ${Chrome.DASHBOARD}: ${storeFile} states no item, which ${deployTarget} creates`);
    }
    const { version } = yield* Chrome.readArchiveManifest(archive);
    if (Option.isNone(token) || Option.isNone(publisher)) {
        return yield* Console.log(`would publish ${archive} to ${Chrome.DASHBOARD}`);
    }
    const client = yield* HttpClient.HttpClient;
    const api = client.pipe(HttpClient.mapRequest(HttpClientRequest.bearerToken(token.value)), HttpClient.filterStatusOk);
    const path = `publishers/${encodeURIComponent(publisher.value)}/items/${encodeURIComponent(item)}`;
    const status = Chrome.fetchStoreStatus(publisher.value, item, token.value);
    const { liveVersions, state: summary } = Chrome.summarizeStatus(yield* status);
    if (liveVersions.includes(version)) {
        return yield* Console.log(`skipped ${archive} for ${Chrome.DASHBOARD}: ${summary}`);
    }
    if (dryRun) {
        return yield* Console.log(`would publish ${archive} to ${Chrome.DASHBOARD}: ${summary}`);
    }
    const processed = Effect.repeat(status, {
        schedule: Schedule.spaced('2 seconds').pipe(Schedule.upTo({ duration: '5 minutes' })),
        until: ({ lastAsyncUploadState }) => lastAsyncUploadState !== 'IN_PROGRESS',
    });
    const answer = yield* HttpClientRequest.bodyFile(HttpClientRequest.post(`${Chrome.API_ORIGIN}/upload/v2/${path}:upload`), archive, { contentType: 'application/zip' }).pipe(
        Effect.flatMap((request) => api.execute(request)),
        Effect.flatMap(HttpClientResponse.schemaBodyJson(Chrome.Upload)),
        Effect.flatMap(({ uploadState }) => (uploadState === 'IN_PROGRESS' ? Effect.map(processed, Struct.get('lastAsyncUploadState')) : Effect.succeed(uploadState))),
        Effect.filterOrFail(
            (uploadState) => uploadState === 'SUCCEEDED',
            (uploadState) => new Cause.UnknownError(uploadState, `${archive} uploads to ${Chrome.DASHBOARD} in state ${uploadState ?? 'UNKNOWN'}, so nothing is submitted for review`),
        ),
        Effect.andThen(api.post(`${Chrome.API_ORIGIN}/v2/${path}:publish`)),
        Effect.flatMap(HttpClientResponse.schemaBodyJson(Chrome.Submitted)),
        Effect.map(({ state, warningInfo }) => [state, ...warningInfo.warnings.map(Struct.get('description'))].join(', ')),
        Effect.catchReason('HttpClientError', 'StatusCodeError', ({ response }, error) => Effect.flatMap(response.text, (body) => new Cause.UnknownError(error, body))),
    );
    yield* Console.log(`${archive} to ${Chrome.DASHBOARD}: ${answer.trim()}`);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Prints gate decisions and planned upload without uploading or submitting, default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
        credential: Schema.String.annotate({ description: 'Environment variable holding the Chrome Web Store OAuth access token', default: Chrome.DEFAULT_CREDENTIAL }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(Chrome.DEFAULT_CREDENTIAL))),
        publisher: Schema.String.annotate({ description: 'Environment variable holding the Chrome Web Store publisher ID', default: Chrome.DEFAULT_PUBLISHER }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(Chrome.DEFAULT_PUBLISHER))),
        deployTarget: Schema.String.annotate({ description: 'Target that creates store.json and its item ID when absent', default: 'deploy' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed('deploy'))),
    }).annotate({
        description: 'Uploads packed Chrome extension archives to the Chrome Web Store API after gating on HEAD tag and credentials, then submits them for review',
    }),
    function* ({ dryRun, credential, publisher, deployTarget }, context) {
        const { files, project, root } = context;
        const [released, token, publisherId] = yield* Effect.all([readReleaseTag(context), Config.option(Config.NonEmptyString(credential)), Config.option(Config.NonEmptyString(publisher))], { concurrency: 'unbounded' });
        const missing = [...(Option.isNone(token) ? [credential] : []), ...(Option.isNone(publisherId) ? [publisher] : [])];
        const gate = (blocked: boolean, reason: string) => {
            if (!blocked) {
                return Effect.void;
            }
            return dryRun ? Console.log(`dry-run ${project.name}: ${reason}`) : Cause.done(`skipped ${project.name}: ${reason}`);
        };
        yield* gate(Option.isNone(released), 'no tag at HEAD');
        yield* gate(missing.length > 0, `${missing.join(', ')} not set`);
        const archives = (yield* files).filter((file) => file.endsWith('.zip') && !posix.basename(file).startsWith('.')).map((file) => join(root, file));
        const projectDir = join(root, project.data.root);
        yield* Effect.forEach(archives, (archive) => publishArchive(archive, projectDir, deployTarget, token, publisherId, dryRun), { discard: true }).pipe(Effect.provide(FetchHttpClient.layer));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
