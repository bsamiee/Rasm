import { Buffer } from 'node:buffer';
import { create, createFileRegistry } from '@bufbuild/protobuf';
import { FieldDescriptorProto_Label, FieldDescriptorProto_Type, FileDescriptorProtoSchema } from '@bufbuild/protobuf/wkt';
import { PROTOBUF_TYPE, SchemaId, SubjectNameStrategyType } from '@confluentinc/schemaregistry';
import { layerMockSchemaRegistry } from '@rasm/schema-registry/client';
import { AvroFormat } from '@rasm/schema-registry/formats/avro';
import { ProtobufFormat } from '@rasm/schema-registry/formats/protobuf';
import { Framing } from '@rasm/schema-registry/framing';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Effect, Layer, Option, Result, Schema, Struct } from 'effect';
import { HttpClient } from 'effect/http';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(1000, 100_000);
const TOPIC = 'inventory';
const CODEC_OPTIONS = { autoRegisterSchemas: true, subjectNameStrategyType: SubjectNameStrategyType.TOPIC };
const STOCK_MESSAGE = Option.getOrThrow(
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

// --- [MODELS] --------------------------------------------------------------------------

const Stock = Schema.Struct({ sku: Schema.String, count: Schema.Int, warehouse: Schema.String });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/schema-registry', () => {
    it('Confluent wire header and message indexes', async ({ bench, random }) => {
        const schemaId = new SchemaId(PROTOBUF_TYPE, 4207, undefined, [1, 0]);
        const rows = Array.map(SIZES, (count) => {
            const source = random.fork(`framing-${count}`);
            const payloads = Array.makeBy(count, () => Buffer.from(source.bytes(source.int(32, 256))));
            const frames = payloads.map((payload) => Result.getOrThrow(Framing.encodeConfluent(TOPIC, payload, { schemaId })).payload);
            return [
                BenchmarkCase.sync(bench, `framing.encodeConfluent ${count} records`, {
                    work: () => payloads.map((payload) => Result.getOrThrow(Framing.encodeConfluent(TOPIC, payload, { schemaId })).payload),
                    validate: (encoded) => assert.deepStrictEqual(encoded, frames),
                }),
                BenchmarkCase.sync(bench, `framing.decodeConfluent ${count} records`, {
                    work: () => frames.map((frame) => Result.getOrThrow(Framing.decodeConfluent(TOPIC, frame, { schemaType: PROTOBUF_TYPE }))),
                    validate: (decoded) =>
                        assert.deepStrictEqual(
                            Array.map(decoded, ({ schemaId: { id, messageIndexes }, payload }) => [id, messageIndexes, payload]),
                            Array.map(payloads, (payload) => [4207, [1, 0], payload]),
                        ),
                    fingerprint: (decoded) => decoded.map(({ schemaId: { id, messageIndexes }, payload }) => [id, messageIndexes, payload]),
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });

    it('registry-bound Avro and Protobuf record codecs', ({ bench, random }) =>
        Effect.gen(function* () {
            const context = yield* Layer.build(
                layerMockSchemaRegistry.pipe(
                    Layer.provide(
                        Layer.succeed(
                            HttpClient.HttpClient,
                            HttpClient.make(() => Effect.die('mock registry made an HTTP request')),
                        ),
                    ),
                ),
            );
            const run = Effect.runPromiseWith(context);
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
                ProtobufFormat.codec(STOCK_MESSAGE, CODEC_OPTIONS),
            ]).pipe(Effect.provide(context));
            const rows = yield* Effect.forEach(SIZES, (count) =>
                Effect.gen(function* () {
                    const source = random.fork(`records-${count}`);
                    const records = Array.makeBy(count, (index) => ({ sku: `sku-${index.toString().padStart(6, '0')}`, count: source.int(0, 50_000), warehouse: source.pick(['central', 'north', 'south', 'harbor']) }));
                    const messages = records.map((record) => create(STOCK_MESSAGE, record));
                    const [avroWire, protobufWire] = yield* Effect.all([Effect.forEach(records, (record) => avro.encode(`${TOPIC}-avro`, record)), Effect.forEach(messages, (message) => protobuf.encode(`${TOPIC}-protobuf`, message))]);
                    return [
                        BenchmarkCase.async(bench, `avroFormat.codec.encode ${count} records`, {
                            work: () => run(Effect.forEach(records, (record) => avro.encode(`${TOPIC}-avro`, record))),
                            validate: (encoded) => assert.deepStrictEqual(Array.map(encoded, Struct.get('payload')), Array.map(avroWire, Struct.get('payload'))),
                            fingerprint: (encoded) => Array.map(encoded, Struct.get('payload')),
                        }),
                        BenchmarkCase.async(bench, `avroFormat.codec.decode ${count} records`, {
                            work: () => run(Effect.forEach(avroWire, ({ payload, headers }) => avro.decode(`${TOPIC}-avro`, payload, headers))),
                            validate: (decoded) => assert.deepStrictEqual(decoded, records),
                        }),
                        BenchmarkCase.async(bench, `protobufFormat.codec.encode ${count} records`, {
                            work: () => run(Effect.forEach(messages, (message) => protobuf.encode(`${TOPIC}-protobuf`, message))),
                            validate: (encoded) => assert.deepStrictEqual(Array.map(encoded, Struct.get('payload')), Array.map(protobufWire, Struct.get('payload'))),
                            fingerprint: (encoded) => Array.map(encoded, Struct.get('payload')),
                        }),
                        BenchmarkCase.async(bench, `protobufFormat.codec.decode ${count} records`, {
                            work: () => run(Effect.forEach(protobufWire, ({ payload, headers }) => protobuf.decode(`${TOPIC}-protobuf`, payload, headers))),
                            validate: (decoded) => assert.deepStrictEqual(decoded, messages),
                        }),
                    ];
                }),
            );
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.runPromise));
});
