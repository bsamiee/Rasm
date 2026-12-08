import { Problem } from '@rasm/http/problem';
import { ByteSize, Effect, ErrorReporter, type LogLevel, Option, type Record, Schema, String } from 'effect';
import { HttpServerRespondable, type HttpServerResponse, type HttpStatus } from 'effect/http';

// --- [ERRORS] --------------------------------------------------------------------------

class CloudEventError
    extends Schema.TaggedError<CloudEventError, { readonly brand: unique symbol }>()('CloudEventError', {
        reason: Schema.TaggedUnion({
            Malformed: {},
            UnsupportedMediaType: { received: Schema.OptionFromOptionalKey(Schema.String), expected: Schema.Array(Schema.String) },
            UnknownEventType: {},
            PayloadTooLarge: { size: Schema.OptionFromOptionalKey(Schema.ByteSize), limit: Schema.ByteSize },
        }),
        subject: Schema.String,
        cause: Schema.optionalKey(Schema.Defect()),
        message: Schema.String,
    })
    implements HttpServerRespondable.Respondable
{
    // --- [SPEC]

    static readonly #byReason = {
        Malformed: { status: 'BadRequest', severity: 'Info' },
        UnsupportedMediaType: { status: 'UnsupportedMediaType', severity: 'Info' },
        UnknownEventType: { status: 'BadRequest', severity: 'Info' },
        PayloadTooLarge: { status: 'PayloadTooLarge', severity: 'Warn' },
    } as const satisfies Record<CloudEventError['reason']['_tag'], { readonly status: HttpStatus.Literal; readonly severity: LogLevel.Severity }>;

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
                        PayloadTooLarge: ({ size, limit }) => [...Option.toArray(size).map((bytes) => ByteSize.format(bytes)), `limit ${ByteSize.format(limit)}`],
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
        return Effect.succeed(Problem.blank(CloudEventError.#byReason[this.reason._tag].status, { detail: this.message }));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CloudEventError };
