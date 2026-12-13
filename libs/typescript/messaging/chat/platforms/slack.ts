import { SlackChat, SlackWebApi } from '@effect/chat-slack';
import { Array, Cause, Config, Effect, Layer, Option, Schema } from 'effect';
import { Chat, type ChatAdapter, type ChatError } from 'effect/chat';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isAttachFailure = Schema.is(SlackChat.SlackAttachFailed);
const extractAttachFailure = (error: ChatError.ChatError): Option.Option<SlackChat.SlackAttachFailed> => Option.liftPredicate(error.reason.cause, isAttachFailure);

const cleanupAttachFailure = Effect.fn('Slack.cleanupAttachFailure')(function* (failure: SlackChat.SlackAttachFailed) {
    const [chat, api] = yield* Effect.all([Chat.Chat, SlackWebApi.SlackWebApi]);
    const messageDeleted = yield* chat.delete(failure.thread, failure.messageId).pipe(
        Effect.as(true),
        Effect.catch((error) => Effect.logWarning('Slack orphan message cleanup failed', Cause.fail(error)).pipe(Effect.as(false))),
    );
    const [deletedFileIds, failedFileIds] = yield* Effect.partition(failure.fileIds, (fileId) =>
        api.call('files.delete', { file: fileId }, { write: true }).pipe(
            Effect.tapError((error) => Effect.logWarning('Slack orphan file cleanup failed', Cause.fail(error))),
            Effect.mapBoth({ onSuccess: () => fileId, onFailure: () => fileId }),
        ),
    );
    return { thread: failure.thread, messageId: failure.messageId, messageDeleted, deletedFileIds, failedFileIds };
});

const loadConfig = (prefix = 'slack') =>
    Config.all({
        botToken: Config.Redacted('botToken'),
        teamId: Config.String('teamId'),
        signingSecret: Config.option(Config.Redacted('signingSecret')),
        appId: Config.String('appId'),
    }).pipe(Config.nested(prefix));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Slack = {
    extractAttachFailure,
    postIdempotent: Effect.fn('Slack.postIdempotent')(function* (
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
                        Effect.map(Array.head),
                        Effect.flatMap(Effect.fromOption(() => error)),
                        Effect.map((first) => ({ posted: { id: first.id, thread: first.thread, timestamp: first.timestamp }, recovered: true })),
                    ),
            ),
        );
    }),
    cleanupAttachFailure,
    postWithOrphanCleanup: Effect.fn('Slack.postWithOrphanCleanup')(function* (thread: Parameters<ChatAdapter.Ops['post']>[0], content: Parameters<ChatAdapter.Ops['post']>[1], onCleanup?: (report: Effect.Success<ReturnType<typeof cleanupAttachFailure>>) => Effect.Effect<void>) {
        return yield* (yield* Chat.Chat).post(thread, content).pipe(
            Effect.tapError((error) =>
                extractAttachFailure(error).pipe(
                    Option.map(cleanupAttachFailure),
                    Effect.transposeOption,
                    Effect.flatMap((report) =>
                        report.pipe(
                            Option.zipWith(Option.fromUndefinedOr(onCleanup), (cleaned, notify) => notify(cleaned)),
                            Effect.transposeOption,
                        ),
                    ),
                ),
            ),
        );
    }),
    layerEndpoints: ({
        eventsPath,
        interactivityPath,
        ...shared
    }: Omit<Parameters<typeof SlackChat.layerWebhook>[0], 'path'> & {
        readonly eventsPath: `/${string}`;
        readonly interactivityPath: `/${string}`;
    }) => Layer.merge(SlackChat.layerWebhook({ path: eventsPath, ...shared }), SlackChat.layerInteractivity({ path: interactivityPath, ...shared })),
    loadConfig,
    layerFromConfig: (prefix?: string) =>
        loadConfig(prefix).pipe(
            Effect.map(({ botToken, teamId }) => SlackChat.layer({ botToken, teamId })),
            Layer.unwrap,
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Slack };
