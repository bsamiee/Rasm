import { SlackChat, SlackWebApi } from '@effect/chat-slack';
import { Array, Config, type Duration, Effect, Layer, Option, type Redacted, Schema } from 'effect';
import { Chat, type ChatAdapter, type ChatError, type ChatHandler, type ChatInteraction, type ChatThread } from 'effect/chat';
import type { Mac } from 'effect/crypto';
import type { HttpRouter } from 'effect/http';

// --- [TYPES] ---------------------------------------------------------------------------

type PostContent = Parameters<ChatAdapter.Ops['post']>[1];

interface IdempotentPostOptions {
    readonly metadata: SlackChat.SlackMetadata;
    readonly after?: string | undefined;
    readonly postOptions?: Omit<SlackChat.SlackPostOptions, 'metadata'> | undefined;
}

interface IdempotentPostResult {
    readonly posted: ChatAdapter.Posted;
    readonly recovered: boolean;
}

interface OrphanCleanupReport {
    readonly thread: ChatThread.ChatThread;
    readonly messageId: string;
    readonly messageDeleted: boolean;
    readonly deletedFileIds: readonly string[];
    readonly failedFileIds: readonly string[];
}

interface SlackEndpointsOptions {
    readonly signingSecret: Redacted.Redacted<string>;
    readonly appId: string;
    readonly eventsPath: `/${string}`;
    readonly interactivityPath: `/${string}`;
    readonly deadline?: Duration.Duration | undefined;
    readonly maxBodyBytes?: number | undefined;
}

interface SlackConfig {
    readonly botToken: Redacted.Redacted<string>;
    readonly teamId: string;
    readonly signingSecret: Redacted.Redacted<string>;
    readonly appId: string;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isAttachFailed = Schema.is(SlackChat.SlackAttachFailed);

const extractAttachFailure = (error: ChatError.ChatError): Option.Option<SlackChat.SlackAttachFailed> => {
    const underlying = error.reason.cause;
    return isAttachFailed(underlying) ? Option.some(underlying) : Option.none();
};

const postIdempotent = Effect.fn('Slack.postIdempotent')(function* (thread: ChatThread.ChatThread, content: PostContent, options: IdempotentPostOptions): Effect.fn.Return<IdempotentPostResult, ChatError.ChatError, Chat.Chat | SlackChat.SlackChat> {
    const chat = yield* Chat.Chat;
    const slack = yield* SlackChat.SlackChat;
    const postEffect = chat.post(thread, content).pipe(
        SlackChat.withPostOptions({ ...options.postOptions, metadata: options.metadata }),
        Effect.map((posted): IdempotentPostResult => ({ posted, recovered: false })),
    );
    return yield* postEffect.pipe(
        Effect.catchIf(
            (error) => error.retry === 'uncertain',
            (error) =>
                slack.findPosts(thread, options.metadata, options.after === undefined ? undefined : { after: options.after }).pipe(
                    Effect.orElseSucceed(Array.empty),
                    Effect.flatMap((matches) => {
                        const [first] = matches;
                        return first === undefined
                            ? Effect.fail(error)
                            : Effect.succeed<IdempotentPostResult>({
                                  posted: { id: first.id, thread: first.thread, timestamp: first.timestamp },
                                  recovered: true,
                              });
                    }),
                ),
        ),
    );
});

const cleanupAttachFailure = Effect.fn('Slack.cleanupAttachFailure')(function* (failure: SlackChat.SlackAttachFailed): Effect.fn.Return<OrphanCleanupReport, never, Chat.Chat | SlackWebApi.SlackWebApi> {
    const chat = yield* Chat.Chat;
    const api = yield* SlackWebApi.SlackWebApi;
    const messageDeleted = yield* chat.delete(failure.thread, failure.messageId).pipe(
        Effect.as(true),
        Effect.catch((error) => Effect.logWarning('Slack orphan message cleanup failed', error).pipe(Effect.as(false))),
    );
    const fileOutcomes = yield* Effect.forEach(failure.fileIds, (fileId) =>
        api.call('files.delete', { file: fileId }, { write: true }).pipe(
            Effect.as({ fileId, deleted: true }),
            Effect.catch((error) => Effect.logWarning('Slack orphan file cleanup failed', error).pipe(Effect.as({ fileId, deleted: false }))),
        ),
    );
    return {
        thread: failure.thread,
        messageId: failure.messageId,
        messageDeleted,
        deletedFileIds: fileOutcomes.filter(({ deleted }) => deleted).map(({ fileId }) => fileId),
        failedFileIds: fileOutcomes.filter(({ deleted }) => !deleted).map(({ fileId }) => fileId),
    };
});

const postWithOrphanCleanup = Effect.fn('Slack.postWithOrphanCleanup')(function* (thread: ChatThread.ChatThread, content: PostContent, onCleanup?: (report: OrphanCleanupReport) => Effect.Effect<void>): Effect.fn.Return<ChatAdapter.Posted, ChatError.ChatError, Chat.Chat | SlackWebApi.SlackWebApi> {
    const chat = yield* Chat.Chat;
    return yield* chat.post(thread, content).pipe(
        Effect.tapError((error) =>
            error.pipe(
                extractAttachFailure,
                Option.match({
                    onNone: () => Effect.void,
                    onSome: (failure) => cleanupAttachFailure(failure).pipe(Effect.flatMap((report) => (onCleanup === undefined ? Effect.void : onCleanup(report)))),
                }),
            ),
        ),
    );
});

const layerEndpoints = (options: SlackEndpointsOptions): Layer.Layer<never, never, HttpRouter.HttpRouter | SlackChat.SlackChat | ChatHandler.ChatHandler | ChatInteraction.Handler | Mac.Mac> =>
    Layer.merge(
        SlackChat.layerWebhook({
            path: options.eventsPath,
            signingSecret: options.signingSecret,
            appId: options.appId,
            deadline: options.deadline,
            maxBodyBytes: options.maxBodyBytes,
        }),
        SlackChat.layerInteractivity({
            path: options.interactivityPath,
            signingSecret: options.signingSecret,
            appId: options.appId,
            deadline: options.deadline,
            maxBodyBytes: options.maxBodyBytes,
        }),
    );

const loadConfig = (prefix = 'SLACK'): Config.Config<SlackConfig> =>
    Config.all({
        botToken: Config.Redacted(`${prefix}_BOT_TOKEN`),
        teamId: Config.String(`${prefix}_TEAM_ID`),
        signingSecret: Config.Redacted(`${prefix}_SIGNING_SECRET`),
        appId: Config.String(`${prefix}_APP_ID`),
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Slack = {
    extractAttachFailure,
    postIdempotent,
    cleanupAttachFailure,
    postWithOrphanCleanup,
    layerEndpoints,
    loadConfig,
    isUncertainError: (error: ChatError.ChatError) => error.retry === 'uncertain',
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Slack, type IdempotentPostOptions, type IdempotentPostResult, type OrphanCleanupReport, type SlackConfig, type SlackEndpointsOptions };
