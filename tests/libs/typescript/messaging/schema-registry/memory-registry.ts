import { SchemaRegistry } from '@rasm/schema-registry/client';
import { Effect, Layer } from 'effect';
import { HttpClient } from 'effect/http';

// --- [SERVICES] ------------------------------------------------------------------------

const memoryRegistry = Layer.effect(SchemaRegistry, SchemaRegistry.make({ baseURLs: ['mock://'] })).pipe(
    Layer.provide(
        Layer.succeed(
            HttpClient.HttpClient,
            HttpClient.make(() => Effect.die('in-memory registry made an HTTP request')),
        ),
    ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { memoryRegistry };
