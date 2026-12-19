import { ReasonError } from '@rasm/errors/reason';
import { ErrorReporter, type LogLevel, Schema } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class MetricsError extends ReasonError.tagged<MetricsError>()('MetricsError', { InvalidName: {}, InvalidUnit: {}, InvalidBoundaries: {}, UnboundedAttributes: { field: Schema.optionalKey(Schema.String) }, CardinalityExceeded: { cardinality: Schema.BigInt, limit: Schema.BigInt } }) {
    static readonly #severity = { InvalidName: 'Error', InvalidUnit: 'Error', InvalidBoundaries: 'Error', UnboundedAttributes: 'Error', CardinalityExceeded: 'Warn' } as const satisfies Record<MetricsError['reason']['_tag'], LogLevel.Severity>;

    override get [ErrorReporter.severity](): LogLevel.Severity {
        return MetricsError.#severity[this.reason._tag];
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { MetricsError };
