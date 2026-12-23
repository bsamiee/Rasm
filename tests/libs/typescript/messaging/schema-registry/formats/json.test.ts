import { JSON_TYPE, JsonDeserializer, SerdeType, SubjectNameStrategyType } from '@confluentinc/schemaregistry';
import { assert, expect, it, layer } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { SchemaRegistry } from '@rasm/schema-registry/client';
import { JsonFormat } from '@rasm/schema-registry/formats/json';
import { Effect, Result, Schema, SchemaIssue } from 'effect';
import { memoryRegistry } from '#/memory-registry';

// --- [TYPES] ---------------------------------------------------------------------------

const Line = Schema.Struct({ sku: Schema.String, quantity: Schema.Int }).annotate({ identifier: 'Line', 'confluent:tags': ['inventory'], 'confluent:rules': ['positive'] });
const Order = Schema.Struct({ primary: Line, secondary: Line, note: Schema.optionalKey(Schema.String) });
const JsonWire = Schema.Struct({ sku: Schema.String, quantity: Schema.FiniteFromString });

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatIssue = SchemaIssue.makeFormatterStandardSchemaV1();

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { dialect: 'draft-2020-12' as const, schemaUri: 'https://json-schema.org/draft/2020-12/schema', definitions: '$defs', otherDefinitions: 'definitions' },
    { dialect: 'draft-07' as const, schemaUri: 'http://json-schema.org/draft-07/schema#', definitions: 'definitions', otherDefinitions: '$defs' },
])('writes $dialect with its own URI and definitions keyword, keeping Confluent annotations', ({ dialect, schemaUri, definitions, otherDefinitions }) => {
    const document = JsonFormat.toJsonSchema(Order, { dialect, title: 'Order' });

    expect(document).toMatchObject({
        $schema: schemaUri,
        title: 'Order',
        type: 'object',
        required: ['primary', 'secondary'],
        properties: { primary: { $ref: `#/${definitions}/Line` }, secondary: { $ref: `#/${definitions}/Line` }, note: { type: 'string' } },
        [definitions]: { Line: { type: 'object', required: ['sku', 'quantity'], properties: { sku: { type: 'string' }, quantity: { type: 'integer' } }, 'confluent:tags': ['inventory'], 'confluent:rules': ['positive'] } },
    });
    expect(document).not.toHaveProperty(otherDefinitions);
});

it('writes the chosen dialect into the registry schema text', () => {
    const info = Result.getOrThrow(JsonFormat.toSchemaInfo(JsonWire, { dialect: 'draft-07' }));
    const document = Schema.decodeSync(Schema.fromJsonString(Schema.JsonObject))(info.schema);

    expect({ schemaType: info.schemaType, ...document }).toMatchObject({ schemaType: JSON_TYPE, $schema: 'http://json-schema.org/draft-07/schema#', type: 'object', required: ['sku', 'quantity'], properties: { sku: { type: 'string' }, quantity: { type: 'string' } } });
});

layer(memoryRegistry.layer, { buildPerTest: true })('JsonFormat.codec', (methods) => {
    const receive = Effect.fnUntraced(function* (body: string) {
        const wire = yield* memoryRegistry.frame('orders', { schemaType: JSON_TYPE, schema: '{"type":"object","properties":{"sku":{"type":"string"},"quantity":{"type":"string"}},"required":["sku","quantity"]}' }, new TextEncoder().encode(body));
        const codec = yield* JsonFormat.codec(JsonWire, { subjectNameStrategyType: SubjectNameStrategyType.TOPIC });
        return yield* codec.decode('orders', wire);
    });

    methods.effect(
        'registers its schema and writes wire values that the Confluent deserializer reads',
        Effect.fnUntraced(function* () {
            const { client } = yield* SchemaRegistry;
            const codec = yield* JsonFormat.codec(JsonWire, { autoRegisterSchemas: true, subjectNameStrategyType: SubjectNameStrategyType.TOPIC });
            const encoded = yield* codec.encode('orders', { sku: 'p-9', quantity: 15 });
            const reference = new JsonDeserializer(client, SerdeType.VALUE, { subjectNameStrategyType: SubjectNameStrategyType.TOPIC });
            assert.deepStrictEqual(yield* Effect.promise(() => reference.deserialize('orders', encoded.payload, encoded.headers)), { sku: 'p-9', quantity: '15' });
            assert.strictEqual((yield* Effect.promise(() => client.getLatestSchemaMetadata('orders-value'))).schemaType, JSON_TYPE);
        }),
    );

    methods.effect(
        'reads a framed message into domain values',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* receive('{"sku":"x-1","quantity":"42"}'), { sku: 'x-1', quantity: 42 });
        }),
    );

    methods.effect(
        'refuses a framed message that is valid on the wire but not in the domain',
        Effect.fnUntraced(function* () {
            const failure = yield* Effect.flip(receive('{"sku":"x-1","quantity":"not numeric"}'));
            assertInstanceOf(failure, Schema.SchemaError);
            assert.deepStrictEqual(
                formatIssue(failure.issue).issues.map(({ path }) => path),
                [['quantity']],
            );
        }),
    );
});
