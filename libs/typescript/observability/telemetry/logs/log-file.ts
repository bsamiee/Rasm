import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const LogFile = {
    Line: Schema.Struct({
        timestamp: Schema.DateTimeUtcFromString,
        severity_text: Schema.String,
        severity_number: Schema.Int,
        body: Schema.String,
        scope: Schema.optionalKey(Schema.String),
        trace_id: Schema.optionalKey(Schema.String),
        span_id: Schema.optionalKey(Schema.String),
        trace_flags: Schema.optionalKey(Schema.String),
        attributes: Schema.optionalKey(Schema.JsonObject),
        resource: Schema.JsonObject,
    }),
    glob: '*.log*',
    backup: (file: string, index: number) => (index === 0 ? file : `${file}.${index}`),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { LogFile };
