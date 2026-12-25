import { ReasonError } from '@rasm/errors/reason';
import { Schema } from 'effect';
import { ChatThread } from 'effect/chat';

// --- [TYPES] ---------------------------------------------------------------------------

class ChatDispatchError extends ReasonError.tagged<ChatDispatchError>()(
    'ChatDispatchError',
    { UnknownTenant: { platform: Schema.String, tenantId: Schema.String }, FollowUpExpired: { command: Schema.String, age: Schema.Duration, limit: Schema.Duration }, WindowExpired: { thread: ChatThread.ChatThread } },
    { severity: { UnknownTenant: 'Warn', FollowUpExpired: 'Warn', WindowExpired: 'Info' }, describe: (value) => (isThread(value) ? ChatThread.toString(value) : undefined) },
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isThread = Schema.is(ChatThread.ChatThread);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChatDispatchError };
