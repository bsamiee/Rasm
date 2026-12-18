import { AVRO_TYPE } from '@confluentinc/schemaregistry';
import { assert, it } from '@effect/vitest';
import { AvroFormat } from '@rasm/schema-registry/formats/avro';
import avro from 'avsc';
import { Effect, Result, Schema, SchemaIssue } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const JsonText = Schema.fromJsonString(Schema.Unknown);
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
const AvroDomain = Schema.Struct({ count: Schema.Int, sku: Schema.String, warehouse: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatIssue = SchemaIssue.makeFormatterStandardSchemaV1();

// --- [COMPOSITION] ---------------------------------------------------------------------

it('format schema info preserves the registry metadata and Avro record declaration', () => {
    const metadata = { properties: { retention: 'monthly' }, tags: { 'Stock.sku': ['internal'] } };
    const info = Result.getOrThrow(AvroFormat.toSchemaInfo(AvroReader, { metadata, references: [{ name: 'Money', subject: 'money-value', version: 2 }] }));
    assert.strictEqual(info.schemaType, AVRO_TYPE);
    assert.deepStrictEqual(Schema.decodeSync(JsonText)(info.schema), AvroReader);
    assert.deepStrictEqual(info.metadata, metadata);
    assert.deepStrictEqual(info.references, [{ name: 'Money', subject: 'money-value', version: 2 }]);
});

it.effect(
    'avro reader resolves a reordered record, dropped writer-only field, int-to-long promotion, and reader default',
    Effect.fnUntraced(function* () {
        const writer = avro.Type.forSchema(AvroWriter);
        const wire = writer.toBuffer({ sku: 'w-9', count: -27, retired: true });
        const codec = AvroFormat.schema(AvroReader, { writerSchema: AvroWriter, domainSchema: AvroDomain });
        assert.deepStrictEqual(yield* Schema.decodeEffect(codec)(wire), { count: -27, sku: 'w-9', warehouse: 'central' });
    }),
);

it.effect(
    'avro binary encoding preserves reader field order and zigzag-encodes the negative integer',
    Effect.fnUntraced(function* () {
        const value = { count: -27, sku: 'w-9', warehouse: 'south' };
        const encoded = yield* Schema.encodeEffect(AvroFormat.schema(AvroReader, { domainSchema: AvroDomain }))(value);
        assert.strictEqual(encoded.toHex(), '3506772d390a736f757468');
    }),
);

it.effect(
    'avro refuses invalid fields and reports both independent property paths',
    Effect.fnUntraced(function* () {
        const encoding = AvroFormat.schema(AvroReader);
        const failure = yield* Schema.encodeEffect(encoding)({ count: 'wrong', sku: 22, warehouse: 'south' }, { errors: 'all' }).pipe(Effect.flip);
        assert.sameDeepMembers(
            formatIssue(failure.issue).issues.map(({ path }) => path),
            [['count'], ['sku']],
        );
    }),
);

it.effect(
    'avro refuses truncated external binary rather than returning a partial record',
    Effect.fnUntraced(function* () {
        const codec = AvroFormat.schema(AvroReader, { domainSchema: AvroDomain });
        const failure = yield* Schema.decodeEffect(codec)(Uint8Array.of(0x36, 0x06, 0x61)).pipe(Effect.flip);
        assert.deepStrictEqual(
            formatIssue(failure.issue).issues.map(({ path }) => path),
            [[]],
        );
    }),
);
