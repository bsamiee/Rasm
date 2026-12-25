import { SlackChat, SlackWebApi } from '@effect/chat-slack';
import { Array, Cause, Effect, Option, Schema } from 'effect';
import { Chat, type ChatAdapter, ChatError, type ChatThread } from 'effect/chat';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isAttachFailure = Schema.is(SlackChat.SlackAttachFailed);

const slackPostOnce = Effect.fn('slackPostOnce')(function* (thread: ChatThread.ChatThread, content: Parameters<ChatAdapter.Ops['post']>[1], { after, ...options }: SlackChat.SlackPostOptions & { readonly after?: string | undefined } = {}) {
    const [chat, slack, api] = yield* Effect.all([Chat.Chat, SlackChat.SlackChat, SlackWebApi.SlackWebApi]);
    const recover = Effect.fnUntraced(function* (error: ChatError.ChatError) {
        const discard = (messageId: string, fileIds: readonly string[], reason: ChatError.ChatErrorReason) =>
            chat.delete(thread, messageId).pipe(
                Effect.catchReason('ChatError', 'NotFound', () => Effect.void),
                Effect.tapError((failure) => Effect.logWarning('Slack message left without its files', Cause.fail(failure))),
                Effect.mapError(() => error),
                Effect.andThen(Effect.forEach(fileIds, (file) => Effect.ignore(api.call('files.delete', { file }, { write: true }), { log: 'Warn', message: 'Slack file left without its message' }), { discard: true })),
                Effect.andThen(new ChatError.ChatError({ platform: error.platform, op: error.op, reason })),
            );
        const { cause } = error.reason;
        const landed = isAttachFailure(cause) || options.metadata === undefined ? Option.none() : yield* slack.findPosts(thread, options.metadata, { after }).pipe(Effect.map(Array.head), Effect.orElseSucceed(Option.none));
        const { id, timestamp } = yield* isAttachFailure(cause) ? discard(cause.messageId, cause.fileIds, cause.reason) : Effect.fromOption(landed, () => error);
        yield* Array.isReadonlyArrayEmpty(content.files ?? []) ? Effect.void : discard(id, [], new ChatError.Transport({ retry: 'retry', detail: 'posted_without_files', cause: error }));
        return { posted: { id, thread, timestamp }, recovered: true };
    });
    return yield* chat.post(thread, content).pipe(
        SlackChat.withPostOptions(options),
        Effect.map((posted) => ({ posted, recovered: false })),
        Effect.catchIf(({ retry }) => retry === 'uncertain', recover),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { slackPostOnce };
