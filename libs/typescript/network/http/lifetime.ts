import { Duration, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isLifetime = Schema.makeIsBetween({ order: Duration.Order })({ minimum: Duration.zero, maximum: Duration.infinity, exclusiveMaximum: true });

// --- [EXPORTS] -------------------------------------------------------------------------

export { isLifetime };
