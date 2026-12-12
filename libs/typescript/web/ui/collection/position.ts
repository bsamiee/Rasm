import { Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePosition = Schema.decodeOption(Schema.NumberFromString.check(Schema.isInt()));

// --- [EXPORTS] -------------------------------------------------------------------------

export { decodePosition };
