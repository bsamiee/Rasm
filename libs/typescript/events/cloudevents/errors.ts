import { ByteSize, Effect, ErrorReporter, type LogLevel, Option, Record, Schema, String } from 'effect';
import { HttpServerRespondable, type HttpServerResponse, HttpStatus, ProblemDetails } from 'effect/http';

// --- [ERRORS] --------------------------------------------------------------------------

class CloudEventError
    extends Schema.TaggedError<CloudEventError, { readonly brand: unique symbol }>()('CloudEventError', {
        reason: Schema.TaggedUnion({
            Malformed: {},
            UnsupportedMediaType: { received: Schema.OptionFromOptionalKey(Schema.String), expected: Schema.Array(Schema.String) },
            UnknownEventType: {},
            PayloadTooLarge: { size: Schema.ByteSize, limit: Schema.ByteSize },
            AbuseProtectionDenied: { received: Schema.OptionFromOptionalKey(Schema.String) },
        }),
        subject: Schema.String,
        cause: Schema.optionalKey(Schema.Defect()),
        message: Schema.String,
    })
    implements HttpServerRespondable.Respondable
{
    // --- [SPEC]

    static readonly #byReason = Record.map(
        {
            Malformed: { status: 'BadRequest', severity: 'Info' },
            UnsupportedMediaType: { status: 'UnsupportedMediaType', severity: 'Info' },
            UnknownEventType: { status: 'BadRequest', severity: 'Info' },
            PayloadTooLarge: { status: 'PayloadTooLarge', severity: 'Warn' },
            AbuseProtectionDenied: { status: 'Forbidden', severity: 'Warn' },
        } as const satisfies Record<CloudEventError['reason']['_tag'], { readonly status: HttpStatus.Literal; readonly severity: LogLevel.Severity }>,
        ({ status, severity }) => ({ status: HttpStatus.fromLiteral(status), title: String.noCase(status, { transform: String.capitalize }), severity }),
    );

    // --- [CONSTRUCTORS]

    static readonly of = (reason: CloudEventError['reason'], subject: string) => (cause?: unknown) =>
        CloudEventError.make({
            reason,
            subject,
            ...(cause === undefined ? {} : { cause }),
            message: [
                subject,
                String.noCase(reason._tag),
                ...CloudEventError.fields.reason.matchOrElse(
                    reason,
                    {
                        UnsupportedMediaType: ({ received, expected }) => [...Option.toArray(received).map((actual) => `received ${actual}`), `expected ${expected.join(', ')}`],
                        PayloadTooLarge: ({ size, limit }) => [ByteSize.format(size), `limit ${ByteSize.format(limit)}`],
                        AbuseProtectionDenied: ({ received }) => Option.toArray(received),
                    },
                    () => [],
                ),
            ].join(' '),
        });

    // --- [REPORTING]

    override get [ErrorReporter.ignore](): boolean {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return CloudEventError.#byReason[this.reason._tag].severity;
    }

    override get [ErrorReporter.attributes](): Record.ReadonlyRecord<string, unknown> {
        return { reason: this.reason._tag, subject: this.subject };
    }

    // --- [HTTP]

    [HttpServerRespondable.symbol](): Effect.Effect<HttpServerResponse.HttpServerResponse> {
        const { status, title } = CloudEventError.#byReason[this.reason._tag];
        return Effect.succeed(ProblemDetails.toResponse({ type: ProblemDetails.blankType, status, title, detail: this.message }));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CloudEventError };
