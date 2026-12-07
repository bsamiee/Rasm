import { Array, Duration, ErrorReporter, type LogLevel, type Record, Schema, String } from 'effect';
import { ChatError } from 'effect/chat';

// --- [ERRORS] --------------------------------------------------------------------------

class ChatRuntimeError extends Schema.TaggedError<ChatRuntimeError, { readonly brand: unique symbol }>()('ChatRuntimeError', {
    reason: Schema.TaggedUnion({
        StoreFailure: {},
        UnknownTenant: { platform: Schema.String, tenantKey: Schema.String },
        FollowUpExpired: { command: Schema.String, age: Schema.Duration, limit: Schema.Duration },
        WindowExpired: { thread: Schema.String },
        RedirectPolicyViolation: { url: Schema.String, detail: Schema.String },
        MissingCapability: { platform: Schema.String, capability: ChatError.Capability },
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    // --- [CONSTRUCTORS]

    static readonly of = (reason: ChatRuntimeError['reason'], subject: string) => (cause?: unknown) => {
        const details = ChatRuntimeError.fields.reason
            .matchOrElse(
                reason,
                {
                    UnknownTenant: ({ platform, tenantKey }) => [`${platform}:${tenantKey}`],
                    FollowUpExpired: ({ command, age, limit }) => [command, `${Duration.format(age)} > ${Duration.format(limit)}`],
                    WindowExpired: ({ thread }) => [thread],
                    RedirectPolicyViolation: ({ url, detail }) => [url, detail].map(String.trim).filter(String.isNonEmpty),
                    MissingCapability: ({ platform, capability }) => [platform, capability],
                },
                Array.empty<string>,
            )
            .join(', ');
        const summary = `${subject}: ${String.noCase(reason._tag)}`;
        return ChatRuntimeError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message: String.isNonEmpty(details) ? `${summary} (${details})` : summary });
    };

    // --- [SPEC]

    static readonly #severityByReason: Record<ChatRuntimeError['reason']['_tag'], LogLevel.Severity> = {
        StoreFailure: 'Error',
        UnknownTenant: 'Warn',
        FollowUpExpired: 'Warn',
        WindowExpired: 'Info',
        RedirectPolicyViolation: 'Error',
        MissingCapability: 'Warn',
    };

    // --- [REPORTING]

    override get [ErrorReporter.ignore]() {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.severity]() {
        return ChatRuntimeError.#severityByReason[this.reason._tag];
    }

    override get [ErrorReporter.attributes]() {
        return { reason: this.reason._tag, subject: this.subject };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChatRuntimeError };
