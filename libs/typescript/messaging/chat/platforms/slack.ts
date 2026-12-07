import { SlackChat, SlackWebApi } from '@effect/chat-slack';
import { Array, Config, type Duration, Effect, Layer, Option, type Redacted, Schema } from 'effect';
import { Chat, type ChatAdapter, type ChatError } from 'effect/chat';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isAttachFailed = Schema.is(SlackChat.SlackAttachFailed);

const extractAttachFailure = (error: ChatError.ChatError): Option.Option<SlackChat.SlackAttachFailed> => (isAttachFailed(error.reason.cause) ? Option.some(error.reason.cause) : Option.none());

const postIdempotent = Effect.fn('Slack.postIdempotent')(function* (
    thread: Parameters<ChatAdapter.Ops['post']>[0],
    content: Parameters<ChatAdapter.Ops['post']>[1],
    options: { readonly metadata: SlackChat.SlackMetadata; readonly after?: string | undefined; readonly postOptions?: Omit<SlackChat.SlackPostOptions, 'metadata'> | undefined },
) {
    const [chat, slack] = yield* Effect.all([Chat.Chat, SlackChat.SlackChat]);
    return yield* chat.post(thread, content).pipe(
        SlackChat.withPostOptions({ ...options.postOptions, metadata: options.metadata }),
        Effect.map((posted) => ({ posted, recovered: false })),
        Effect.catchIf(
            (error) => error.retry === 'uncertain',
            (error) =>
                slack.findPosts(thread, options.metadata, options.after === undefined ? undefined : { after: options.after }).pipe(
                    Effect.orElseSucceed(Array.empty),
                    Effect.flatMap(([first]) => (first === undefined ? error : Effect.succeed({ posted: { id: first.id, thread: first.thread, timestamp: first.timestamp }, recovered: true }))),
                ),
        ),
    );
});

const cleanupAttachFailure = Effect.fn('Slack.cleanupAttachFailure')(function* (failure: SlackChat.SlackAttachFailed) {
    const [chat, api] = yield* Effect.all([Chat.Chat, SlackWebApi.SlackWebApi]);
    const messageDeleted = yield* chat.delete(failure.thread, failure.messageId).pipe(
        Effect.as(true),
        Effect.catch((error) => Effect.logWarning('Slack orphan message cleanup failed', error).pipe(Effect.as(false))),
    );
    const [deletedFileIds, failedFileIds] = yield* Effect.partition(failure.fileIds, (fileId) =>
        api.call('files.delete', { file: fileId }, { write: true }).pipe(
            Effect.tapError((error) => Effect.logWarning('Slack orphan file cleanup failed', error)),
            Effect.mapBoth({ onSuccess: () => fileId, onFailure: () => fileId }),
        ),
    );
    return { thread: failure.thread, messageId: failure.messageId, messageDeleted, deletedFileIds, failedFileIds };
});

const postWithOrphanCleanup = Effect.fn('Slack.postWithOrphanCleanup')(function* (thread: Parameters<ChatAdapter.Ops['post']>[0], content: Parameters<ChatAdapter.Ops['post']>[1], onCleanup?: (report: Effect.Success<ReturnType<typeof cleanupAttachFailure>>) => Effect.Effect<void>) {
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

const layerEndpoints = ({
    eventsPath,
    interactivityPath,
    ...shared
}: {
    readonly signingSecret: Redacted.Redacted<string>;
    readonly appId: string;
    readonly eventsPath: `/${string}`;
    readonly interactivityPath: `/${string}`;
    readonly deadline?: Duration.Duration | undefined;
    readonly maxBodyBytes?: number | undefined;
}) => Layer.merge(SlackChat.layerWebhook({ path: eventsPath, ...shared }), SlackChat.layerInteractivity({ path: interactivityPath, ...shared }));

const loadConfig = (prefix = 'SLACK') =>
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
    layerFromConfig: (prefix?: string) =>
        loadConfig(prefix).pipe(
            Effect.map(({ botToken, teamId }) => SlackChat.layer({ botToken, teamId })),
            Layer.unwrap,
        ),
    isUncertainError: (error: ChatError.ChatError) => error.retry === 'uncertain',
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Slack };
