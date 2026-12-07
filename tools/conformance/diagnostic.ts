import { Formatter, Result, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const ENCODE_JSON = Schema.encodeUnknownResult(Schema.fromJsonString(Schema.Unknown));

const formatJson = (value: unknown): string => Result.getOrElse(ENCODE_JSON(value), () => Formatter.format(value));

// --- [EXPORTS] -------------------------------------------------------------------------

export { formatJson };
