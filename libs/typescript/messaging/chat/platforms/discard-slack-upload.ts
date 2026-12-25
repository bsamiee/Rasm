import { type SlackChat, SlackWebApi } from '@effect/chat-slack';
import { Cause, Effect } from 'effect';
import { Chat } from 'effect/chat';

// --- [OPERATIONS] ----------------------------------------------------------------------

const discardSlackUpload = Effect.fn('discardSlackUpload')(function* ({ thread, messageId, fileIds }: Pick<SlackChat.SlackAttachFailed, 'thread' | 'messageId' | 'fileIds'>) {
    const [chat, api] = yield* Effect.all([Chat.Chat, SlackWebApi.SlackWebApi]);
    const messageDeleted = yield* chat.delete(thread, messageId).pipe(
        Effect.catchReason('ChatError', 'NotFound', () => Effect.void),
        Effect.as(true),
        Effect.catch((error) => Effect.as(Effect.logWarning('Slack message left without its files', Cause.fail(error)), false)),
    );
    const removeFile = (file: string) =>
        api.call('files.delete', { file }, { write: true }).pipe(
            Effect.tapError((error) => Effect.logWarning('Slack file left without its message', Cause.fail(error))),
            Effect.mapBoth({ onSuccess: () => file, onFailure: () => file }),
        );
    const [deletedFileIds, failedFileIds] = messageDeleted ? yield* Effect.partition(fileIds, removeFile) : [[], fileIds];
    return { thread, messageId, messageDeleted, deletedFileIds, failedFileIds };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { discardSlackUpload };
