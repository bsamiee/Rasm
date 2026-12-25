import { ReasonError } from '@rasm/errors/reason';
import { problem } from '@rasm/http/message/problem';
import { Effect, ErrorReporter, type LogLevel, Schema } from 'effect';
import { HttpServerRespondable, type HttpStatus } from 'effect/http';

// --- [TYPES] ---------------------------------------------------------------------------

class HostingError extends ReasonError.tagged<HostingError>()('HostingError', { Unavailable: { status: Schema.optionalKey(Schema.Int) }, Unconfigured: {}, Missing: {}, Invalid: {}, Unsupported: { fields: Schema.NonEmptyArray(Schema.String) }, Limited: {} }) {
    static readonly #rows = {
        Unavailable: { severity: 'Error', status: 'ServiceUnavailable' },
        Unconfigured: { severity: 'Error', status: 'ServiceUnavailable' },
        Missing: { severity: 'Warn', status: 'InternalServerError' },
        Invalid: { severity: 'Warn', status: 'InternalServerError' },
        Unsupported: { severity: 'Warn', status: 'InternalServerError' },
        Limited: { severity: 'Warn', status: 'TooManyRequests' },
    } as const satisfies Record<HostingError['reason']['_tag'], { readonly severity: LogLevel.Severity; readonly status: HttpStatus.Literal }>;

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return HostingError.#rows[this.reason._tag].severity;
    }

    override get [ErrorReporter.ignore](): boolean {
        return this.reason._tag === 'Limited';
    }

    [HttpServerRespondable.symbol]() {
        return Effect.succeed(problem(HostingError.#rows[this.reason._tag].status));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostingError };
