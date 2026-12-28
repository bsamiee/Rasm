import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Timestamp = Schema.String.check(
    Schema.makeFilter((text) => /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+\-]\d{2}:?\d{2})$/iv.test(text) && Number.isFinite(Date.parse(text)), { expected: 'ISO 8601 timestamp with a time zone' }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Timestamp };
