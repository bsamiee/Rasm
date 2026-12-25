import type { Effect, Schema } from 'effect';
import type { SchemaRegistryError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Headers = Readonly<Record<string, unknown>>;

interface SchemaCodec<in out A, out RD = never, out RE = never> {
    readonly encode: (topic: string, value: A, headers?: Headers) => Effect.Effect<{ readonly payload: Uint8Array; readonly headers: Headers }, SchemaRegistryError | Schema.SchemaError, RE>;
    readonly decode: (topic: string, payload: Uint8Array, headers?: Headers) => Effect.Effect<A, SchemaRegistryError | Schema.SchemaError, RD>;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export type { SchemaCodec };
