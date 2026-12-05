import { Array, Effect, ErrorReporter, type LogLevel, Record, Schema, String } from 'effect';
import { HttpServerRespondable, type HttpServerResponse, HttpStatus, ProblemDetails } from 'effect/http';

// --- [ERRORS] --------------------------------------------------------------------------

class HostingError
    extends Schema.TaggedError<HostingError, { readonly brand: unique symbol }>()('HostingError', {
        reason: Schema.TaggedUnion({
            TemplateUnavailable: { status: Schema.Finite },
            TemplateMalformed: {},
            RenderFailed: {},
            RenderTimeout: {},
            HydrationFailed: {},
            InvalidPolicy: { directive: Schema.String },
            MissingAuthProvider: {},
            UnsupportedBinding: { variable: Schema.String, kind: Schema.String },
            UnsupportedConfiguration: { fields: Schema.Array(Schema.String) },
            InvalidConfiguration: {},
            BuildOutputInvalid: {},
            AssetStagingFailed: {},
            RemoteApiFailed: { status: Schema.Finite },
            SiteAssetFailed: {},
        }),
        subject: Schema.String,
        cause: Schema.optionalKey(Schema.Defect()),
        message: Schema.String,
    })
    implements HttpServerRespondable.Respondable
{
    // --- [CONSTRUCTORS]

    static readonly of = (reason: HostingError['reason'], subject: string) => {
        const details = HostingError.fields.reason.matchOrElse(
            reason,
            {
                TemplateUnavailable: ({ status }) => [`HTTP ${status}`],
                InvalidPolicy: ({ directive }) => [directive],
                UnsupportedBinding: ({ variable, kind }) => [variable, kind],
                UnsupportedConfiguration: ({ fields }) => [fields.join(', ')],
                RemoteApiFailed: ({ status }) => [`HTTP ${status}`],
            },
            Array.empty<string>,
        );
        const message = [subject, String.noCase(reason._tag), ...details].filter(String.isNonEmpty).join(' ');
        return (cause?: unknown) => HostingError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message });
    };

    // --- [REPORTING]

    override get [ErrorReporter.ignore](): boolean {
        return false;
    }

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return this.reason._tag === 'TemplateUnavailable' || this.reason._tag === 'RenderTimeout' ? 'Warn' : 'Error';
    }

    override get [ErrorReporter.attributes](): Record.ReadonlyRecord<string, unknown> {
        return { reason: this.reason._tag, subject: this.subject };
    }

    // --- [HTTP]

    get status(): number {
        return responses[this.reason._tag].status;
    }

    [HttpServerRespondable.symbol](): Effect.Effect<HttpServerResponse.HttpServerResponse> {
        return Effect.succeed(responses[this.reason._tag]);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const responses = Record.map(
    {
        TemplateUnavailable: 'ServiceUnavailable',
        TemplateMalformed: 'InternalServerError',
        RenderFailed: 'InternalServerError',
        RenderTimeout: 'ServiceUnavailable',
        HydrationFailed: 'InternalServerError',
        InvalidPolicy: 'InternalServerError',
        MissingAuthProvider: 'ServiceUnavailable',
        UnsupportedBinding: 'InternalServerError',
        UnsupportedConfiguration: 'InternalServerError',
        InvalidConfiguration: 'InternalServerError',
        BuildOutputInvalid: 'InternalServerError',
        AssetStagingFailed: 'InternalServerError',
        RemoteApiFailed: 'BadGateway',
        SiteAssetFailed: 'InternalServerError',
    } as const satisfies Record<HostingError['reason']['_tag'], HttpStatus.Literal>,
    (literal) => ProblemDetails.toResponse({ type: ProblemDetails.blankType, status: HttpStatus.fromLiteral(literal), title: String.noCase(literal, { transform: String.capitalize }) }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostingError };
