import { Buffer } from 'node:buffer';
import { create, createFileRegistry, fromBinary, fromJson, type MessageInitShape, setExtension, toBinary } from '@bufbuild/protobuf';
import { FieldDescriptorProto_Label, FieldDescriptorProto_Type, FieldOptionsSchema, file_google_protobuf_duration, file_google_protobuf_timestamp, FileDescriptorProtoSchema, FileDescriptorSetSchema, TimestampSchema, DurationSchema } from '@bufbuild/protobuf/wkt';
import { createValidator } from '@bufbuild/protovalidate';
import { field, FieldRulesSchema, file_buf_validate_validate } from '@bufbuild/protovalidate/gen/buf/validate/validate_pb.js';
import { AVRO_TYPE, JSON_TYPE, PROTOBUF_TYPE, JsonDeserializer, ProtobufDeserializer, SchemaId, SerdeType, SubjectNameStrategyType } from '@confluentinc/schemaregistry';
import { assert, expect, it, layer } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { SchemaRegistry } from '@rasm/schema-registry/client';
import { AvroFormat } from '@rasm/schema-registry/formats/avro';
import { JsonFormat } from '@rasm/schema-registry/formats/json';
import { ProtobufFormat } from '@rasm/schema-registry/formats/protobuf';
import avro from 'avsc';
import { Effect, Layer, Option, Result, Schema, SchemaIssue } from 'effect';
import { HttpClient } from 'effect/http';

// --- [MODELS] --------------------------------------------------------------------------

const Line = Schema.Struct({ sku: Schema.String, quantity: Schema.Int }).annotate({ identifier: 'Line', 'confluent:tags': ['inventory'] });
const Order = Schema.Struct({ primary: Line, secondary: Line, note: Schema.optionalKey(Schema.String) });
const JsonText = Schema.fromJsonString(Schema.Unknown);
const JsonWire = Schema.Struct({ sku: Schema.String, quantity: Schema.FiniteFromString });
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

const fieldOptions = (rule: MessageInitShape<typeof FieldRulesSchema>) => {
    const options = create(FieldOptionsSchema);
    setExtension(options, field, create(FieldRulesSchema, rule));
    return options;
};

const validatedFile = createFileRegistry(
    create(FileDescriptorProtoSchema, {
        name: 'inventory.proto',
        package: 'audit.inventory',
        syntax: 'proto3',
        dependency: ['buf/validate/validate.proto'],
        messageType: [
            {
                name: 'Inventory',
                oneofDecl: [{ name: 'selector' }],
                nestedType: [
                    {
                        name: 'BinsEntry',
                        options: { mapEntry: true },
                        field: [
                            { name: 'key', number: 1, label: FieldDescriptorProto_Label.OPTIONAL, type: FieldDescriptorProto_Type.STRING },
                            { name: 'value', number: 2, label: FieldDescriptorProto_Label.OPTIONAL, type: FieldDescriptorProto_Type.STRING },
                        ],
                    },
                ],
                field: [
                    { name: 'warehouse_code', jsonName: 'warehouseCode', number: 1, label: FieldDescriptorProto_Label.OPTIONAL, type: FieldDescriptorProto_Type.STRING, oneofIndex: 0, options: fieldOptions({ type: { case: 'string', value: { minLen: 3n } } }) },
                    { name: 'labels', number: 2, label: FieldDescriptorProto_Label.REPEATED, type: FieldDescriptorProto_Type.STRING, options: fieldOptions({ type: { case: 'repeated', value: { items: { type: { case: 'string', value: { minLen: 3n } } } } } }) },
                    { name: 'bins', number: 3, label: FieldDescriptorProto_Label.REPEATED, type: FieldDescriptorProto_Type.MESSAGE, typeName: '.audit.inventory.Inventory.BinsEntry', options: fieldOptions({ type: { case: 'map', value: { values: { type: { case: 'string', value: { minLen: 3n } } } } } }) },
                ],
            },
        ],
    }),
    (name) => (name === 'buf/validate/validate.proto' ? file_buf_validate_validate : undefined),
);
const Inventory = Option.fromUndefinedOr(validatedFile.getMessage('audit.inventory.Inventory')).pipe(Option.getOrThrow);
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

it.effect(
    'protobuf binary and JSON implement Timestamp wire and RFC 3339 mapping',
    Effect.fnUntraced(function* () {
        const value = create(TimestampSchema, { seconds: 7n, nanos: 125_000_000 });
        const binary = ProtobufFormat.schema(TimestampSchema);
        const json = ProtobufFormat.json(TimestampSchema);
        const expectedWire = Uint8Array.fromHex('080710c0b2cd3b');
        assert.deepStrictEqual(yield* Schema.encodeEffect(binary)(value), expectedWire);
        assert.deepStrictEqual(yield* Schema.decodeEffect(binary)(expectedWire), value);
        const timestamp = '1970-01-01T00:00:07.125Z';
        assert.strictEqual(yield* Schema.encodeEffect(json)(value), timestamp);
        assert.deepStrictEqual(yield* Schema.decodeEffect(json)(timestamp), value);
    }),
);

it.effect(
    'protobuf message schema rejects a structurally similar message with a different descriptor',
    Effect.fnUntraced(function* () {
        const value = create(DurationSchema, { seconds: 7n, nanos: 125_000_000 });
        const failure = yield* Schema.decodeUnknownEffect(ProtobufFormat.message(TimestampSchema))(value).pipe(Effect.flip);

        expect(failure.message).toContain('google.protobuf.Timestamp');
    }),
);

it.effect.each([
    { label: 'oneof local case', json: { warehouseCode: 'ab' }, path: ['selector', 'value'] },
    { label: 'repeated element', json: { labels: ['valid', 'ab'] }, path: ['labels', 1] },
    { label: 'map value', json: { bins: { east: 'valid', west: 'ab' } }, path: ['bins', 'west'] },
])(
    'protovalidate maps $label violations to the corresponding JS object path',
    Effect.fnUntraced(function* ({ json, path }) {
        const validator = createValidator({ registry: validatedFile });
        const invalid = fromJson(Inventory, json);
        const reference = validator.validate(Inventory, invalid);

        expect(reference).toMatchObject({ kind: 'invalid', violations: [{ ruleId: 'string.min_len' }] });

        const schema = ProtobufFormat.message(Inventory, { validator });
        const failure = yield* Schema.decodeEffect(schema)(invalid).pipe(Effect.flip);
        const { issues } = formatIssue(failure.issue);
        assert.deepStrictEqual(
            issues.map((issue) => issue.path),
            [path],
        );

        expect(issues[0]?.message).toContain('[string.min_len]');
    }),
);

it.effect(
    'protobuf validator options construct a working registry for the descriptor and accept valid entries',
    Effect.fnUntraced(function* () {
        const codec = ProtobufFormat.json(Inventory, { validator: {} });
        const json = { warehouseCode: 'abc', labels: ['valid'], bins: { west: 'xyz' } };
        assert.deepStrictEqual(yield* Schema.decodeEffect(codec)(json), fromJson(Inventory, json));
        const failure = yield* Schema.decodeEffect(codec)({ ...json, warehouseCode: 'x' }).pipe(Effect.flip);
        assert.deepStrictEqual(
            formatIssue(failure.issue).issues.map(({ path }) => path),
            [['selector', 'value']],
        );
    }),
);

it.effect(
    'file descriptor set decoding and encoding preserve all descriptor protos and permit independent message resolution',
    Effect.fnUntraced(function* () {
        const set = create(FileDescriptorSetSchema, { file: [file_google_protobuf_timestamp.proto, file_google_protobuf_duration.proto] });
        const registry = yield* Schema.decodeEffect(ProtobufFormat.fileRegistry)(toBinary(FileDescriptorSetSchema, set));
        assert.strictEqual(registry.getMessage('google.protobuf.Timestamp')?.typeName, TimestampSchema.typeName);
        assert.strictEqual(registry.getMessage('google.protobuf.Duration')?.typeName, DurationSchema.typeName);
        const encoded = yield* Schema.encodeEffect(ProtobufFormat.fileRegistry)(registry);
        assert.sameDeepMembers(fromBinary(FileDescriptorSetSchema, encoded).file, set.file);
    }),
);

it('protobuf schema info contains a base64 FileDescriptorProto, not a FileDescriptorSet', () => {
    const info = Result.getOrThrow(ProtobufFormat.toSchemaInfo(file_google_protobuf_timestamp));
    assert.strictEqual(info.schemaType, PROTOBUF_TYPE);
    assert.deepStrictEqual(fromBinary(FileDescriptorProtoSchema, Buffer.from(info.schema, 'base64')), file_google_protobuf_timestamp.proto);
});

layer(
    SchemaRegistry.layerMock.pipe(
        Layer.provide(
            Layer.succeed(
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
            const id = yield* call('orders-value', (client) =>
                client.register(
                    'orders-value',
                    {
                        schemaType: JSON_TYPE,
                        schema: '{"type":"object","properties":{"sku":{"type":"string"},"quantity":{"type":"string"}},"required":["sku","quantity"]}',
                    },
                    false,
                ),
            );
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

    test.effect(
        'protobuf registry codec accepts canonical external binary and preserves message indexes',
        Effect.fnUntraced(function* () {
            const { client } = yield* SchemaRegistry;
            const codec = yield* ProtobufFormat.codec(TimestampSchema, { autoRegisterSchemas: true, subjectNameStrategyType: SubjectNameStrategyType.TOPIC });
            const value = create(TimestampSchema, { seconds: 7n, nanos: 125_000_000 });
            const encoded = yield* codec.encode('timers', value);
            const reference = new ProtobufDeserializer(client, SerdeType.VALUE, { subjectNameStrategyType: SubjectNameStrategyType.TOPIC });
            assert.deepStrictEqual(yield* Effect.promise(() => reference.deserialize('timers', encoded.payload, encoded.headers)), value);
            const definition = yield* Effect.promise(() => client.getLatestSchemaMetadata('timers-value'));
            const other = create(TimestampSchema, { seconds: 19n, nanos: 250_000_000 });
            const external = Buffer.concat([new SchemaId(PROTOBUF_TYPE, definition.id, undefined, [0]).idToBytes(), toBinary(TimestampSchema, other)]);
            assert.deepStrictEqual(yield* codec.decode('timers', external), other);
        }),
    );
});
