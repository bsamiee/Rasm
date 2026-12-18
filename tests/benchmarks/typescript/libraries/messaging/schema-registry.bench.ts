import { Buffer } from 'node:buffer';
import { create, createFileRegistry, toBinary } from '@bufbuild/protobuf';
import { BinaryWriter } from '@bufbuild/protobuf/wire';
import { FieldDescriptorProto_Label, FieldDescriptorProto_Type, FileDescriptorProtoSchema } from '@bufbuild/protobuf/wkt';
import { SubjectNameStrategyType } from '@confluentinc/schemaregistry';
import { Workload } from '@rasm/bench/workload';
import { SchemaRegistry } from '@rasm/schema-registry/client';
import { AvroFormat } from '@rasm/schema-registry/formats/avro';
import { ProtobufFormat } from '@rasm/schema-registry/formats/protobuf';
import { Array, Effect, identity, Option, Schema } from 'effect';
import { HttpClient } from 'effect/http';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CODEC_OPTIONS = { autoRegisterSchemas: true, subjectNameStrategyType: SubjectNameStrategyType.TOPIC };
const ID_BYTES = 5;
const FIRST_MESSAGE = Uint8Array.of(0);

// --- [MODELS] --------------------------------------------------------------------------

const Stock = Schema.Struct({ sku: Schema.String, count: Schema.Int, warehouse: Schema.String });
const StockMessage = Option.getOrThrow(
    Option.fromUndefinedOr(
        createFileRegistry(
            create(FileDescriptorProtoSchema, {
                name: 'inventory.proto',
                package: 'bench.inventory',
                syntax: 'proto3',
                messageType: [
                    {
                        name: 'Stock',
                        field: [
                            { name: 'sku', jsonName: 'sku', number: 1, label: FieldDescriptorProto_Label.OPTIONAL, type: FieldDescriptorProto_Type.STRING },
                            { name: 'count', jsonName: 'count', number: 2, label: FieldDescriptorProto_Label.OPTIONAL, type: FieldDescriptorProto_Type.INT32 },
                            { name: 'warehouse', jsonName: 'warehouse', number: 3, label: FieldDescriptorProto_Label.OPTIONAL, type: FieldDescriptorProto_Type.STRING },
                        ],
                    },
                ],
            }),
            () => undefined,
        ).getMessage('bench.inventory.Stock'),
    ),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const bodies = (encoded: readonly { readonly payload: Uint8Array }[]) => Buffer.concat(encoded.map(({ payload }) => payload.subarray(ID_BYTES))).toString('hex');

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/schema-registry', () => {
    it('Avro and Protobuf records framed with registered schemas', ({ bench, random }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Effect.context<never>());
            const registry = yield* SchemaRegistry.make({ baseURLs: ['mock://'] }).pipe(
                Effect.provideService(
                    HttpClient.HttpClient,
                    HttpClient.make(() => Effect.die('Mock registry made an HTTP request')),
                ),
            );
            const [avro, protobuf] = yield* Effect.all([
                AvroFormat.codec(
                    {
                        type: 'record',
                        name: 'Stock',
                        namespace: 'bench.inventory',
                        fields: [
                            { name: 'sku', type: 'string' },
                            { name: 'count', type: 'int' },
                            { name: 'warehouse', type: 'string' },
                        ],
                    },
                    { ...CODEC_OPTIONS, domainSchema: Stock },
                ),
                ProtobufFormat.codec(StockMessage, CODEC_OPTIONS),
            ]).pipe(Effect.provideService(SchemaRegistry, registry));
            const inputs = yield* Effect.forEach([1000, 10_000], (count) =>
                Effect.gen(function* () {
                    const draw = random.fork(`records ${count}`);
                    const records = Array.makeBy(count, (index) => ({ sku: `sku-${index}`, count: draw.int(0, 50_000), warehouse: draw.pick(['central', 'north', 'south', 'harbor']) }));
                    const messages = records.map((record) => create(StockMessage, record));
                    const [avroWire, protobufWire] = yield* Effect.all([Effect.forEach(records, (record) => avro.encode('avro', record)), Effect.forEach(messages, (message) => protobuf.encode('protobuf', message))]);
                    return [count, { records, messages, avroWire, protobufWire }] as const;
                }),
            );
            yield* Effect.promise(() =>
                Workload.measure(bench, inputs, (workload) => [
                    workload('avroCodec.encode records', {
                        work: ({ records }) => run(Effect.forEach(records, (record) => avro.encode('avro', record))),
                        verify: (encoded, { records }) => assert.strictEqual(bodies(encoded), Buffer.concat(records.map(({ sku, count, warehouse }) => new BinaryWriter().sint32(sku.length).raw(Buffer.from(sku)).sint32(count).sint32(warehouse.length).raw(Buffer.from(warehouse)).finish())).toString('hex')),
                        digest: bodies,
                        cost: identity,
                    }),
                    workload('avroCodec.decode records', { work: ({ avroWire }) => run(Effect.forEach(avroWire, ({ payload, headers }) => avro.decode('avro', payload, headers))), verify: (decoded, { records }) => assert.deepStrictEqual(decoded, records), cost: identity }),
                    workload('protobufCodec.encode records', {
                        work: ({ messages }) => run(Effect.forEach(messages, (message) => protobuf.encode('protobuf', message))),
                        verify: (encoded, { messages }) => assert.strictEqual(bodies(encoded), Buffer.concat(messages.flatMap((message) => [FIRST_MESSAGE, toBinary(StockMessage, message)])).toString('hex')),
                        digest: bodies,
                        cost: identity,
                    }),
                    workload('protobufCodec.decode records', { work: ({ protobufWire }) => run(Effect.forEach(protobufWire, ({ payload, headers }) => protobuf.decode('protobuf', payload, headers))), verify: (decoded, { messages }) => assert.deepStrictEqual(decoded, messages), cost: identity }),
                ]),
            );
        }).pipe(Effect.scoped, Effect.runPromise));
});
