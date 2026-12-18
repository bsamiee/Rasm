import { Buffer } from 'node:buffer';
import { create, createFileRegistry, fromBinary, fromJson, type MessageInitShape, setExtension, toBinary } from '@bufbuild/protobuf';
import { DurationSchema, FieldDescriptorProto_Label, FieldDescriptorProto_Type, FieldOptionsSchema, file_google_protobuf_duration, file_google_protobuf_timestamp, FileDescriptorProtoSchema, FileDescriptorSetSchema, TimestampSchema } from '@bufbuild/protobuf/wkt';
import { createValidator } from '@bufbuild/protovalidate';
import { field, FieldRulesSchema, file_buf_validate_validate } from '@bufbuild/protovalidate/gen/buf/validate/validate_pb.js';
import { PROTOBUF_TYPE, ProtobufDeserializer, SchemaId, SerdeType, SubjectNameStrategyType } from '@confluentinc/schemaregistry';
import { assert, expect, it, layer } from '@effect/vitest';
import { SchemaRegistry } from '@rasm/schema-registry/client';
import { ProtobufFormat } from '@rasm/schema-registry/formats/protobuf';
import { Effect, Layer, Option, Result, Schema, SchemaIssue } from 'effect';
import { HttpClient } from 'effect/http';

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
