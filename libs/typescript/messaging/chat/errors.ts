import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Schema } from 'effect';
import { ChatThread } from 'effect/chat';

// --- [ERRORS] --------------------------------------------------------------------------

class ChatDispatchError extends ReasonError.tagged<ChatDispatchError>()('ChatDispatchError', {
    UnknownTenant: { platform: Schema.String, tenantId: Schema.String },
    FollowUpExpired: { command: Schema.String, age: Schema.Duration, limit: Schema.Duration },
    WindowExpired: { thread: ChatThread.ChatThread },
}) {
    // --- [FORMATTING]

    static override describe(value: unknown) {
        return Schema.is(ChatThread.ChatThread)(value) ? ChatThread.toString(value) : undefined;
    }

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.reason._tag === 'WindowExpired' ? 'Info' : 'Warn';
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChatDispatchError };
