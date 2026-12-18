import { Buffer } from 'node:buffer';
import { JSON_TYPE, JsonDeserializer, SchemaId, SerdeType, SubjectNameStrategyType } from '@confluentinc/schemaregistry';
import { assert, expect, it, layer } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { SchemaRegistry } from '@rasm/schema-registry/client';
import { JsonFormat } from '@rasm/schema-registry/formats/json';
import { Effect, Layer, Schema, SchemaIssue } from 'effect';
import { HttpClient } from 'effect/http';

// --- [MODELS] --------------------------------------------------------------------------

const Line = Schema.Struct({ sku: Schema.String, quantity: Schema.Int }).annotate({ identifier: 'Line', 'confluent:tags': ['inventory'] });
const Order = Schema.Struct({ primary: Line, secondary: Line, note: Schema.optionalKey(Schema.String) });
const JsonWire = Schema.Struct({ sku: Schema.String, quantity: Schema.FiniteFromString });

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatIssue = SchemaIssue.makeFormatterStandardSchemaV1();

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    { dialect: 'draft-2020-12' as const, schemaUri: 'https://json-schema.org/draft/2020-12/schema', definitions: '$defs', otherDefinitions: 'definitions' },
    { dialect: 'draft-07' as const, schemaUri: 'http://json-schema.org/draft-07/schema#', definitions: 'definitions', otherDefinitions: '$defs' },
])('json schema $dialect emits the matching dialect URI, reference paths, and required fields', ({ dialect, schemaUri, definitions, otherDefinitions }) => {
    const document = JsonFormat.toJsonSchema(Order, { dialect, title: 'Order' });

    expect(document).toMatchObject({
        $schema: schemaUri,
        title: 'Order',
        type: 'object',
        required: ['primary', 'secondary'],
        properties: { primary: { $ref: `#/${definitions}/Line` }, secondary: { $ref: `#/${definitions}/Line` }, note: { type: 'string' } },
        [definitions]: { Line: { type: 'object', required: ['sku', 'quantity'], properties: { sku: { type: 'string' }, quantity: { type: 'integer' } }, 'confluent:tags': ['inventory'] } },
    });
    expect(document).not.toHaveProperty(otherDefinitions);
});

layer(
    Layer.effect(
        SchemaRegistry,
        SchemaRegistry.make({ baseURLs: ['mock://'] }).pipe(
            Effect.provideService(
                HttpClient.HttpClient,
                HttpClient.make(() => Effect.die('Mock registry made an HTTP request')),
            ),
        ),
    ),
    { buildPerTest: true },
)('registry codecs', (test) => {
    test.effect(
        'json registers its schema and transforms domain numbers through a reference Confluent deserializer',
        Effect.fnUntraced(function* () {
            const { client } = yield* SchemaRegistry;
            const codec = yield* JsonFormat.codec(JsonWire, { autoRegisterSchemas: true, subjectNameStrategyType: SubjectNameStrategyType.TOPIC });
            const encoded = yield* codec.encode('orders', { sku: 'p-9', quantity: 15 });
            const reference = new JsonDeserializer(client, SerdeType.VALUE, { subjectNameStrategyType: SubjectNameStrategyType.TOPIC });
            assert.deepStrictEqual(yield* Effect.promise(() => reference.deserialize('orders', encoded.payload, encoded.headers)), { sku: 'p-9', quantity: '15' });
            const definition = yield* Effect.promise(() => client.getLatestSchemaMetadata('orders-value'));
            assert.strictEqual(definition.schemaType, JSON_TYPE);
            const external = Buffer.concat([new SchemaId(JSON_TYPE, definition.id).idToBytes(), Buffer.from('{"sku":"x-1","quantity":"42"}')]);
            assert.deepStrictEqual(yield* codec.decode('orders', external), { sku: 'x-1', quantity: 42 });
        }),
    );

    test.effect(
        'json registry codec rejects wire-valid strings that cannot decode to domain numbers',
        Effect.fnUntraced(function* () {
            const { call } = yield* SchemaRegistry;
            const id = yield* call('orders-value', (client) => client.register('orders-value', { schemaType: JSON_TYPE, schema: '{"type":"object","properties":{"sku":{"type":"string"},"quantity":{"type":"string"}},"required":["sku","quantity"]}' }, false));
            const codec = yield* JsonFormat.codec(JsonWire, { subjectNameStrategyType: SubjectNameStrategyType.TOPIC });
            const external = Buffer.concat([new SchemaId(JSON_TYPE, id).idToBytes(), Buffer.from('{"sku":"x-1","quantity":"not numeric"}')]);
            const failure = yield* codec.decode('orders', external).pipe(Effect.flip);
            assertInstanceOf(failure, Schema.SchemaError);
            assert.deepStrictEqual(
                formatIssue(failure.issue).issues.map(({ path }) => path),
                [['quantity']],
            );
        }),
    );
});
