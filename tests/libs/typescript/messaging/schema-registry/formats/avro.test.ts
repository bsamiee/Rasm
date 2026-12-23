import { AVRO_TYPE, AvroDeserializer, SerdeType, SubjectNameStrategyType } from '@confluentinc/schemaregistry';
import { assert, it, layer } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { SchemaRegistry } from '@rasm/schema-registry/client';
import { AvroFormat } from '@rasm/schema-registry/formats/avro';
import avro from 'avsc';
import { Effect, Result, Schema, SchemaIssue } from 'effect';
import { memoryRegistry } from '#/memory-registry';

// --- [TYPES] ---------------------------------------------------------------------------

const JsonText = Schema.fromJsonString(Schema.Unknown);
const AvroDomain = Schema.Struct({ count: Schema.Int, sku: Schema.String, warehouse: Schema.String });
const PositiveStock = AvroDomain.mapFields((fields) => ({ ...fields, count: fields.count.check(Schema.isGreaterThan(0)) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatIssue = SchemaIssue.makeFormatterStandardSchemaV1();

// --- [FIXTURES] ------------------------------------------------------------------------

const AvroWriter = {
    type: 'record',
    name: 'Stock',
    fields: [
        { name: 'sku', type: 'string' },
        { name: 'count', type: 'int' },
        { name: 'retired', type: 'boolean' },
    ],
} satisfies Parameters<typeof avro.Type.forSchema>[0];
const AvroReader = {
    type: 'record',
    name: 'Stock',
    fields: [
        { name: 'count', type: 'long' },
        { name: 'sku', type: 'string' },
        { name: 'warehouse', type: 'string', default: 'central' },
    ],
} satisfies Parameters<typeof avro.Type.forSchema>[0];

// --- [TESTS] ---------------------------------------------------------------------------

it('describes a record for the registry with its metadata and references', () => {
    const metadata = { properties: { retention: 'monthly' }, tags: { 'Stock.sku': ['internal'] } };
    const info = Result.getOrThrow(AvroFormat.toSchemaInfo(AvroReader, { metadata, references: [{ name: 'Money', subject: 'money-value', version: 2 }] }));
    assert.strictEqual(info.schemaType, AVRO_TYPE);
    assert.deepStrictEqual(Schema.decodeSync(JsonText)(info.schema), AvroReader);
    assert.deepStrictEqual(info.metadata, metadata);
    assert.deepStrictEqual(info.references, [{ name: 'Money', subject: 'money-value', version: 2 }]);
});

it.effect(
    'resolves a writer record into reader order, types, fields and defaults',
    Effect.fnUntraced(function* () {
        const writer = avro.Type.forSchema(AvroWriter);
        const wire = writer.toBuffer({ sku: 'w-9', count: -27, retired: true });
        const codec = AvroFormat.schema(AvroReader, { writerSchema: AvroWriter, domainSchema: AvroDomain });
        assert.deepStrictEqual(yield* Schema.decodeEffect(codec)(wire), { count: -27, sku: 'w-9', warehouse: 'central' });
    }),
);

it.effect(
    'writes fields in schema order with zigzag integers',
    Effect.fnUntraced(function* () {
        const value = { count: -27, sku: 'w-9', warehouse: 'south' };
        const encoded = yield* Schema.encodeEffect(AvroFormat.schema(AvroReader, { domainSchema: AvroDomain }))(value);
        assert.strictEqual(encoded.toHex(), '3506772d390a736f757468');
    }),
);

it.effect(
    'refuses a record at every field of the wrong type',
    Effect.fnUntraced(function* () {
        const failure = yield* Schema.encodeEffect(AvroFormat.schema(AvroReader))({ count: 'wrong', sku: 22, warehouse: 'south' }, { errors: 'all' }).pipe(Effect.flip);
        assert.sameDeepMembers(
            formatIssue(failure.issue).issues.map(({ path }) => path),
            [['count'], ['sku']],
        );
    }),
);

it.effect(
    'refuses truncated binary rather than returning a partial record',
    Effect.fnUntraced(function* () {
        const codec = AvroFormat.schema(AvroReader, { domainSchema: AvroDomain });
        const failure = yield* Schema.decodeEffect(codec)(Uint8Array.of(0x36, 0x06, 0x61)).pipe(Effect.flip);
        assert.deepStrictEqual(
            formatIssue(failure.issue).issues.map(({ path }) => path),
            [[]],
        );
    }),
);

layer(memoryRegistry.layer, { buildPerTest: true })('AvroFormat.codec', (methods) => {
    const receive = Effect.fnUntraced(function* (hex: string) {
        const schema = yield* Schema.encodeEffect(JsonText)(AvroReader);
        const wire = yield* memoryRegistry.frame('stock', { schemaType: AVRO_TYPE, schema }, Uint8Array.fromHex(hex));
        const codec = yield* AvroFormat.codec(AvroReader, { subjectNameStrategyType: SubjectNameStrategyType.TOPIC, domainSchema: PositiveStock });
        return yield* codec.decode('stock', wire);
    });

    methods.effect(
        'registers its schema and writes a record that the Confluent deserializer reads',
        Effect.fnUntraced(function* () {
            const { client } = yield* SchemaRegistry;
            const codec = yield* AvroFormat.codec(AvroReader, { autoRegisterSchemas: true, subjectNameStrategyType: SubjectNameStrategyType.TOPIC, domainSchema: AvroDomain });
            const encoded = yield* codec.encode('stock', { count: 9, sku: 'w-9', warehouse: 'south' });
            const reference = new AvroDeserializer(client, SerdeType.VALUE, { subjectNameStrategyType: SubjectNameStrategyType.TOPIC });
            assert.deepStrictEqual({ ...(yield* Effect.promise(() => reference.deserialize('stock', encoded.payload, encoded.headers))) }, { count: 9, sku: 'w-9', warehouse: 'south' });
            assert.strictEqual((yield* Effect.promise(() => client.getLatestSchemaMetadata('stock-value'))).schemaType, AVRO_TYPE);
        }),
    );

    methods.effect(
        'reads a framed record into its domain schema',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* receive('0806772d390a736f757468'), { count: 4, sku: 'w-9', warehouse: 'south' });
        }),
    );

    methods.effect(
        'refuses a framed record that breaks its domain schema at the field',
        Effect.fnUntraced(function* () {
            const failure = yield* Effect.flip(receive('3506772d390a736f757468'));
            assertInstanceOf(failure, Schema.SchemaError);
            assert.deepStrictEqual(
                formatIssue(failure.issue).issues.map(({ path }) => path),
                [['count']],
            );
        }),
    );
});
