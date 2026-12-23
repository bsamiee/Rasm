import { Buffer } from 'node:buffer';
import { SchemaId, type SchemaInfo, SerdeType, TopicNameStrategy } from '@confluentinc/schemaregistry';
import { SchemaRegistry } from '@rasm/schema-registry/client';
import { Effect, Layer } from 'effect';
import { HttpClient } from 'effect/http';

// --- [COMPOSITION] ---------------------------------------------------------------------

const memoryRegistry = {
    layer: Layer.effect(
        SchemaRegistry,
        SchemaRegistry.make({ baseURLs: ['mock://'] }).pipe(
            Effect.provideService(
                HttpClient.HttpClient,
                HttpClient.make(() => Effect.die('in-memory registry made an HTTP request')),
            ),
        ),
    ),
    frame: Effect.fnUntraced(function* (topic: string, info: SchemaInfo & { readonly schemaType: string }, payload: Uint8Array, messageIndexes?: number[]) {
        const { call } = yield* SchemaRegistry;
        const subject = yield* Effect.promise(() => Promise.resolve(TopicNameStrategy(topic, SerdeType.VALUE)));
        const id = yield* call(subject, (client) => client.register(subject, info, false));
        return Buffer.concat([new SchemaId(info.schemaType, id, undefined, messageIndexes).idToBytes(), payload]);
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { memoryRegistry };
