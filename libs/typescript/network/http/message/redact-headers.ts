import { Array, Layer } from 'effect';
import { Headers } from 'effect/http';

// --- [OPERATIONS] ----------------------------------------------------------------------

const redactHeaders = (names: readonly (string | RegExp)[]): Layer.Layer<never> => Layer.effect(Headers.CurrentRedactedNames, Headers.CurrentRedactedNames.useSync(Array.union(names)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { redactHeaders };
