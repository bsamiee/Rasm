import { ByteSize, Effect, ErrorReporter, type LogLevel, Option, Record, Schema, String } from 'effect';
import { HttpServerRespondable, type HttpServerResponse, HttpStatus, ProblemDetails } from 'effect/http';

// --- [ERRORS] --------------------------------------------------------------------------

class CloudEventError
    extends Schema.TaggedError<CloudEventError, { readonly brand: unique symbol }>()('CloudEventError', {
        reason: Schema.TaggedUnion({
            InvalidEnvelope: { detail: Schema.String },
            InvalidAttribute: { attribute: Schema.String, detail: Schema.String },
            UnsupportedSpecVersion: { received: Schema.String, supported: Schema.String },
            UnsupportedMediaType: { received: Schema.OptionFromOptionalKey(Schema.String), expected: Schema.String },
            UnknownEventType: { type: Schema.String },
            PayloadTooLarge: { size: Schema.ByteSize, limit: Schema.ByteSize },
            AbuseProtectionDenied: { origin: Schema.OptionFromOptionalKey(Schema.String), detail: Schema.String },
            FormatError: { format: Schema.String, detail: Schema.String },
        }),
        subject: Schema.String,
        cause: Schema.optionalKey(Schema.Defect()),
        message: Schema.String,
    })
    implements HttpServerRespondable.Respondable
{
    // --- [SPEC]

    static readonly #spec = Record.map(
        {
            InvalidEnvelope: { status: 'BadRequest', severity: 'Info' },
            InvalidAttribute: { status: 'BadRequest', severity: 'Info' },
            UnsupportedSpecVersion: { status: 'BadRequest', severity: 'Info' },
            UnsupportedMediaType: { status: 'UnsupportedMediaType', severity: 'Info' },
            UnknownEventType: { status: 'BadRequest', severity: 'Info' },
            PayloadTooLarge: { status: 'PayloadTooLarge', severity: 'Warn' },
            AbuseProtectionDenied: { status: 'Forbidden', severity: 'Warn' },
            FormatError: { status: 'BadRequest', severity: 'Info' },
        } as const satisfies Record<CloudEventError['reason']['_tag'], { readonly status: HttpStatus.Literal; readonly severity: LogLevel.Severity }>,
        ({ status, severity }) => ({
            status: HttpStatus.fromLiteral(status),
            title: String.noCase(status, { transform: String.capitalize }),
            severity,
        }),
    );

    // --- [CONSTRUCTORS]

    static readonly of = (reason: CloudEventError['reason'], subject: string) => (cause?: unknown) => {
        const details = CloudEventError.fields.reason.match(reason, {
            InvalidEnvelope: ({ detail }) => [detail],
            InvalidAttribute: ({ attribute, detail }) => (attribute === subject ? [detail] : [attribute, detail]),
            UnsupportedSpecVersion: ({ received, supported }) => [...(String.hasNonWhitespace(received) ? [`received ${String.trim(received)}`] : []), `supported ${supported}`],
            UnsupportedMediaType: ({ received, expected }) => [
                ...received.pipe(
                    Option.filter(String.hasNonWhitespace),
                    Option.map((actual) => `received ${String.trim(actual)}`),
                    Option.toArray,
                ),
                ...(String.hasNonWhitespace(expected) ? [`expected ${String.trim(expected)}`] : []),
            ],
            UnknownEventType: ({ type }) => [type],
            PayloadTooLarge: ({ size, limit }) => [ByteSize.format(size), `limit ${ByteSize.format(limit)}`],
            AbuseProtectionDenied: ({ origin, detail }) => [...Option.toArray(origin), detail],
            FormatError: ({ format, detail }) => (format === subject ? [detail] : [format, detail]),
        });
        return CloudEventError.make({
            reason,
            subject,
            ...(cause === undefined ? {} : { cause }),
            message: [subject, String.noCase(reason._tag), ...details].map(String.trim).filter(String.isNonEmpty).join(' '),
        });
    };

    static readonly invalidEnvelope = (subject: string, detail: string) => CloudEventError.of({ _tag: 'InvalidEnvelope', detail }, subject);
    static readonly invalidAttribute = (attribute: string, detail: string) => CloudEventError.of({ _tag: 'InvalidAttribute', attribute, detail }, attribute);
    static readonly unsupportedSpecVersion = (received: string, supported = '1.0') => CloudEventError.of({ _tag: 'UnsupportedSpecVersion', received, supported }, 'specversion');
    static readonly unsupportedMediaType = (received: Option.Option<string>, expected: string, subject = 'content-type') => CloudEventError.of({ _tag: 'UnsupportedMediaType', received, expected }, subject);
    static readonly unknownEventType = (type: string) => CloudEventError.of({ _tag: 'UnknownEventType', type }, 'type');
    static readonly payloadTooLarge = (size: ByteSize.Input, limit: ByteSize.Input, subject = 'payload') => CloudEventError.of({ _tag: 'PayloadTooLarge', size: ByteSize.fromInputUnsafe(size), limit: ByteSize.fromInputUnsafe(limit) }, subject);
    static readonly abuseProtectionDenied = (origin: Option.Option<string>, detail: string) => CloudEventError.of({ _tag: 'AbuseProtectionDenied', origin, detail }, 'webhook-request-origin');
    static readonly formatError = (format: string, detail: string, subject = format) => CloudEventError.of({ _tag: 'FormatError', format, detail }, subject);

    // --- [REPORTING]

    override get [ErrorReporter.ignore](): boolean {
        return this[ErrorReporter.severity] === 'Info';
    }

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return CloudEventError.#spec[this.reason._tag].severity;
    }

    override get [ErrorReporter.attributes](): Record.ReadonlyRecord<string, unknown> {
        return { reason: this.reason._tag, subject: this.subject };
    }

    // --- [HTTP]

    get status(): number {
        return CloudEventError.#spec[this.reason._tag].status;
    }

    [HttpServerRespondable.symbol](): Effect.Effect<HttpServerResponse.HttpServerResponse> {
        const { status, title } = CloudEventError.#spec[this.reason._tag];
        return Effect.succeed(ProblemDetails.toResponse({ type: ProblemDetails.blankType, status, title, detail: this.message }));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CloudEventError };
