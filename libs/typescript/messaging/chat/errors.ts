import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Schema } from 'effect';
import { ChatThread } from 'effect/chat';

// --- [TYPES] ---------------------------------------------------------------------------

class ChatDispatchError extends ReasonError.tagged<ChatDispatchError>()('ChatDispatchError', { UnknownTenant: { platform: Schema.String, tenantId: Schema.String }, FollowUpExpired: { command: Schema.String, age: Schema.Duration, limit: Schema.Duration }, WindowExpired: { thread: ChatThread.ChatThread } }) {
    static override describe(value: unknown) {
        return isThread(value) ? ChatThread.toString(value) : undefined;
    }

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.reason._tag === 'WindowExpired' ? 'Info' : 'Warn';
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isThread = Schema.is(ChatThread.ChatThread);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChatDispatchError };
