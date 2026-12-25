import { create, createFileRegistry, fromBinary, fromJson, type MessageInitShape, setExtension, toBinary } from '@bufbuild/protobuf';
import { DurationSchema, FieldDescriptorProto_Label, FieldDescriptorProto_Type, FieldOptionsSchema, file_google_protobuf_duration, file_google_protobuf_timestamp, FileDescriptorProtoSchema, FileDescriptorSetSchema, TimestampSchema } from '@bufbuild/protobuf/wkt';
import { createValidator } from '@bufbuild/protovalidate';
import { field, FieldRulesSchema, file_buf_validate_validate } from '@bufbuild/protovalidate/gen/buf/validate/validate_pb.js';
import { assert, expect, it } from '@effect/vitest';
import { ProtobufSchemaFormat } from '@rasm/schema-registry/formats/protobuf';
import { Effect, Option, Schema, SchemaIssue } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatIssue = SchemaIssue.makeFormatterStandardSchemaV1();

// --- [FIXTURES] ------------------------------------------------------------------------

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

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'refuses a message of another type whose fields look the same',
    Effect.fnUntraced(function* () {
        const value = create(DurationSchema, { seconds: 7n, nanos: 125_000_000 });
        const failure = yield* Effect.flip(Schema.decodeEffect(new ProtobufSchemaFormat(TimestampSchema).message)(value));

        expect(failure.message).toContain('google.protobuf.Timestamp');
    }),
);

it.effect.each([
    { label: 'oneof local case', json: { warehouseCode: 'ab' }, path: ['selector', 'value'] },
    { label: 'repeated element', json: { labels: ['valid', 'ab'] }, path: ['labels', 1] },
    { label: 'map value', json: { bins: { east: 'valid', west: 'ab' } }, path: ['bins', 'west'] },
])(
    'reports a broken $label rule at the path of its JavaScript value',
    Effect.fnUntraced(function* ({ json, path }) {
        const failure = yield* Effect.flip(Schema.decodeEffect(new ProtobufSchemaFormat(Inventory, { validator: createValidator({ registry: validatedFile }) }).message)(fromJson(Inventory, json)));
        const { issues } = formatIssue(failure.issue);
        assert.deepStrictEqual(
            issues.map((issue) => issue.path),
            [path],
        );

        expect(issues[0]?.message).toContain('[string.min_len]');
    }),
);

it.effect.each([
    { label: 'a message that breaks a rule', wire: toBinary(Inventory, fromJson(Inventory, { warehouseCode: 'x' })), path: ['selector', 'value'] },
    { label: 'a truncated message', wire: Uint8Array.of(0x0a, 0x05, 0x61), path: [] },
])(
    'refuses $label at path $path',
    Effect.fnUntraced(function* ({ wire, path }) {
        const failure = yield* Schema.decodeEffect(new ProtobufSchemaFormat(Inventory, { validator: {} }).binary())(wire).pipe(Effect.flip);
        assert.deepStrictEqual(
            formatIssue(failure.issue).issues.map((issue) => issue.path),
            [path],
        );
    }),
);

it.effect(
    'applies validation rules to messages read from JSON',
    Effect.fnUntraced(function* () {
        const codec = new ProtobufSchemaFormat(Inventory, { validator: {} }).json();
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
    'reads a descriptor set into a registry and writes every file back',
    Effect.fnUntraced(function* () {
        const set = create(FileDescriptorSetSchema, { file: [file_google_protobuf_timestamp.proto, file_google_protobuf_duration.proto] });
        const registry = yield* Schema.decodeEffect(ProtobufSchemaFormat.FileRegistry)(toBinary(FileDescriptorSetSchema, set));
        assert.strictEqual(registry.getMessage('google.protobuf.Timestamp')?.typeName, TimestampSchema.typeName);
        assert.strictEqual(registry.getMessage('google.protobuf.Duration')?.typeName, DurationSchema.typeName);
        const encoded = yield* Schema.encodeEffect(ProtobufSchemaFormat.FileRegistry)(registry);
        assert.sameDeepMembers(fromBinary(FileDescriptorSetSchema, encoded).file, set.file);
    }),
);
