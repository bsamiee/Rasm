import { Array, Effect, ErrorReporter, type LogLevel, type Record, Schema, String } from 'effect';
import { HttpServerRespondable, HttpStatus, ProblemDetails } from 'effect/http';

// --- [ERRORS] --------------------------------------------------------------------------

class HostingError
    extends Schema.TaggedError<HostingError, { readonly brand: unique symbol }>()('HostingError', {
        reason: Schema.TaggedUnion({
            TemplateUnavailable: { status: Schema.optionalKey(Schema.Int) },
            TemplateMalformed: {},
            RenderFailed: {},
            RenderTimeout: {},
            InvalidPolicy: { directive: Schema.String },
            MissingAuthProvider: {},
            UnsupportedBinding: { variable: Schema.String, kind: Schema.String },
            UnsupportedConfiguration: { fields: Schema.NonEmptyArray(Schema.String) },
            InvalidConfiguration: {},
            BuildOutputInvalid: {},
            AssetStagingFailed: {},
            SiteAssetFailed: {},
        }),
        subject: Schema.String,
        cause: Schema.optionalKey(Schema.Defect()),
        message: Schema.String,
    })
    implements HttpServerRespondable.Respondable
{
    // --- [TABLES]

    static readonly #defaultMeta = { status: 'InternalServerError', severity: 'Error' } as const satisfies { readonly status: HttpStatus.Literal; readonly severity: LogLevel.Severity };
    static readonly #overrides: Partial<Record<HostingError['reason']['_tag'], { readonly status: HttpStatus.Literal; readonly severity: LogLevel.Severity }>> = {
        TemplateUnavailable: { status: 'ServiceUnavailable', severity: 'Warn' },
        RenderTimeout: { status: 'ServiceUnavailable', severity: 'Warn' },
        MissingAuthProvider: { status: 'ServiceUnavailable', severity: 'Error' },
    };
    static readonly #meta = (tag: HostingError['reason']['_tag']) => HostingError.#overrides[tag] ?? HostingError.#defaultMeta;

    // --- [CONSTRUCTORS]

    static readonly of = (reason: HostingError['reason'], subject: string) => (cause?: unknown) => {
        const details = HostingError.fields.reason.matchOrElse(
            reason,
            {
                TemplateUnavailable: ({ status }) => (status === undefined ? [] : [`HTTP ${status}`]),
                InvalidPolicy: ({ directive }) => [directive],
                UnsupportedBinding: ({ variable, kind }) => [variable, kind],
                UnsupportedConfiguration: ({ fields }) => [fields.join(', ')],
            },
            Array.empty<string>,
        );
        const message = [subject, String.noCase(reason._tag), ...details].map(String.trim).filter(String.isNonEmpty).join(' ');
        return HostingError.make({ reason, subject, ...(cause === undefined ? {} : { cause }), message });
    };

    // --- [REPORTING]

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return HostingError.#meta(this.reason._tag).severity;
    }

    override get [ErrorReporter.attributes](): Record.ReadonlyRecord<string, unknown> {
        return { reason: this.reason._tag, subject: this.subject };
    }

    // --- [HTTP]

    [HttpServerRespondable.symbol]() {
        const { status } = HostingError.#meta(this.reason._tag);
        return Effect.succeed(
            ProblemDetails.toResponse({
                type: ProblemDetails.blankType,
                status: HttpStatus.fromLiteral(status),
                title: String.noCase(status, { transform: String.capitalize }),
            }),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostingError };
