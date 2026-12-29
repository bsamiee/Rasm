import { SlackChat } from '@effect/chat-slack';
import { Array, Effect, Schema } from 'effect';
import { Chat, type ChatAdapter, ChatError, type ChatThread } from 'effect/chat';
import { discardSlackUpload } from '#/platforms/discard-slack-upload';

// --- [TYPES] ---------------------------------------------------------------------------

interface PostOnceOptions<R> extends SlackChat.SlackPostOptions {
    readonly after?: string | undefined;
    readonly onDiscard?: ((report: Effect.Success<ReturnType<typeof discardSlackUpload>>) => Effect.Effect<void, never, R>) | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isAttachFailure = Schema.is(SlackChat.SlackAttachFailed);

const postToSlackOnce = Effect.fn('postToSlackOnce')(function* <R = never>(thread: ChatThread.ChatThread, content: Parameters<ChatAdapter.Ops['post']>[1], { after, onDiscard = () => Effect.void, ...options }: PostOnceOptions<R> = {}) {
    const [chat, slack] = yield* Effect.all([Chat.Chat, SlackChat.SlackChat]);
    const recover = Effect.fnUntraced(function* (error: ChatError.ChatError) {
        const { cause } = error.reason;
        const discard = (upload: Parameters<typeof discardSlackUpload>[0], reason: ChatError.ChatErrorReason) =>
            discardSlackUpload(upload).pipe(
                Effect.tap(onDiscard),
                Effect.flatMap(({ messageDeleted }) => Effect.fail(messageDeleted ? new ChatError.ChatError({ platform: error.platform, op: error.op, reason }) : error)),
            );
        const find =
            options.metadata === undefined
                ? Effect.fail(error)
                : slack.findPosts(thread, options.metadata, { after }).pipe(
                      Effect.mapError(() => error),
                      Effect.flatMap((posts) => Effect.fromOption(Array.head(posts), () => error)),
                  );
        const { id, timestamp } = yield* isAttachFailure(cause) ? discard(cause, cause.reason) : find;
        yield* Array.isReadonlyArrayEmpty(content.files ?? []) ? Effect.void : discard({ thread, messageId: id, fileIds: [] }, new ChatError.Transport({ retry: 'retry', detail: 'posted_without_files', cause: error }));
        return { posted: { id, thread, timestamp }, recovered: true };
    });
    return yield* chat.post(thread, content).pipe(
        SlackChat.withPostOptions(options),
        Effect.map((posted) => ({ posted, recovered: false })),
        Effect.catchIf(({ retry }) => retry === 'uncertain', recover),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { postToSlackOnce };
