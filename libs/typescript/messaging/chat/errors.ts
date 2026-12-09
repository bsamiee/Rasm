import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Schema } from 'effect';
import { ChatThread } from 'effect/chat';

// --- [ERRORS] --------------------------------------------------------------------------

class ChatDispatchError extends Schema.TaggedError<ChatDispatchError, { readonly brand: unique symbol }>()(
    'ChatDispatchError',
    ReasonError.fields({
        UnknownTenant: { platform: Schema.String, tenantId: Schema.String },
        FollowUpExpired: { command: Schema.String, age: Schema.Duration, limit: Schema.Duration },
        WindowExpired: { thread: ChatThread.ChatThread },
    }),
) {
    // --- [CONSTRUCTORS]

    static readonly #formatValue = (value: unknown) => (Schema.is(ChatThread.ChatThread)(value) ? ChatThread.toString(value) : undefined);

    static readonly of = (reason: ChatDispatchError['reason'], subject: string, cause?: unknown) => ChatDispatchError.make(ReasonError.input(reason, subject, cause, ChatDispatchError.#formatValue));

    static readonly from = (reason: ChatDispatchError['reason'], subject: string) => (cause?: unknown) => ChatDispatchError.of(reason, subject, cause);

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.reason._tag === 'WindowExpired' ? 'Info' : 'Warn';
    }

    override get [ErrorReporter.ignore](): boolean {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.attributes]() {
        return ReasonError.attributes(this);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChatDispatchError };
