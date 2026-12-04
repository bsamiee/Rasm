import { Duration, Effect, ErrorReporter, Function, Option, Schema, String } from 'effect';
import { HttpServerRespondable, type HttpServerResponse, HttpStatus, ProblemDetails } from 'effect/http';

// --- [CONSTANTS] -----------------------------------------------------------------------

const unauthorized = ProblemDetails.toResponse({
    type: ProblemDetails.blankType,
    status: HttpStatus.fromLiteral('Unauthorized'),
    title: 'Unauthorized',
});
const unsupportedMediaType = ProblemDetails.toResponse({
    type: ProblemDetails.blankType,
    status: HttpStatus.fromLiteral('UnsupportedMediaType'),
    title: 'Unsupported Media Type',
});
const forbidden = ProblemDetails.toResponse({
    type: ProblemDetails.blankType,
    status: HttpStatus.fromLiteral('Forbidden'),
    title: 'Forbidden',
});

// --- [ERRORS] --------------------------------------------------------------------------

class WebhookError extends Schema.TaggedError<WebhookError, { readonly brand: unique symbol }>()('WebhookError', {
    reason: Schema.TaggedUnion({
        Unsigned: {},
        Mismatch: {},
        Stale: { skew: Schema.Duration },
        UnsupportedMediaType: { received: Schema.OptionFromOptionalKey(Schema.String), expected: Schema.String },
        BlockedDestination: { url: Schema.String, detail: Schema.String },
    }),
    subject: Schema.String,
    cause: Schema.optionalKey(Schema.Defect()),
    message: Schema.String,
}) {
    static readonly of = (reason: WebhookError['reason'], subject: string) => {
        const parts = WebhookError.fields.reason.match(reason, {
            Unsigned: Function.constant(['unsigned']),
            Mismatch: Function.constant(['mismatch']),
            Stale: ({ skew }) => ['stale', Duration.format(skew)],
            UnsupportedMediaType: ({ received, expected }) => ['unsupported media type', formatMediaType(received, expected)],
            BlockedDestination: ({ url, detail }) => ['blocked', url, detail],
        });
        const message = [subject, ...parts].filter(String.isNonEmpty).join(' ');
        return (cause?: unknown) => WebhookError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message });
    };
    override readonly [ErrorReporter.ignore]: boolean = !WebhookError.fields.reason.guards.BlockedDestination(this.reason);

    [HttpServerRespondable.symbol]() {
        return Effect.succeed(responseByReason[this.reason._tag]);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const responseByReason: Readonly<Record<WebhookError['reason']['_tag'], HttpServerResponse.HttpServerResponse>> = {
    Unsigned: unauthorized,
    Mismatch: unauthorized,
    Stale: unauthorized,
    UnsupportedMediaType: unsupportedMediaType,
    BlockedDestination: forbidden,
};

const formatMediaType = (received: Option.Option<string>, expected: string) =>
    [
        Option.match(Option.filter(Option.map(received, String.trim), String.isNonEmpty), {
            onNone: Function.constant(''),
            onSome: (value) => `received ${value}`,
        }),
        String.isNonEmpty(expected) ? `expected ${expected}` : '',
    ]
        .filter(String.isNonEmpty)
        .join(', ');

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebhookError };
