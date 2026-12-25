import { DateTime, Function } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const dateOf = Function.flow((millis: number) => DateTime.makeUnsafe(millis), DateTime.toDateUtc);

// --- [EXPORTS] -------------------------------------------------------------------------

export { dateOf };
