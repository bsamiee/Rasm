import { Workload } from '@rasm/bench/workload';
import { CloudEvent } from '@rasm/cloudevents/event';
import { JsonFormat } from '@rasm/cloudevents/formats/json';
import { ProtobufFormat } from '@rasm/cloudevents/formats/protobuf';
import { Array, DateTime, Effect, identity, Option, Result, Schema, Stream } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CHUNK = 64 * 1024;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeJson = Schema.decodeSync(Schema.fromJsonString(Schema.Unknown));
const encodeJson = Schema.encodeSync(Schema.fromJsonString(Schema.Unknown));

const builds = (count: number, draw: { readonly int: (minimum: number, maximum: number) => number }) =>
    Array.makeBy(count, (index) => ({
        specversion: '1.0' as const,
        id: `build-${index}`,
        source: '/ci/pipelines/release',
        type: 'com.example.build.completed',
        subject: `component-${draw.int(0, 999)}`,
        time: DateTime.formatIso(DateTime.makeUnsafe(1_765_000_000_000 + index * 1000)),
        datacontenttype: 'application/json',
        data: { step: index, artifact: `component-${draw.int(0, 999)}.tar`, percent: draw.int(0, 100) },
    }));

const received = (events: readonly CloudEvent[]) => events.map(({ specversion, id, source, type, subject, time, datacontenttype, data }) => ({ specversion, id, source, type, subject, time: time && DateTime.formatIso(time), datacontenttype, data: Option.getOrNull(data) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/cloudevents', () => {
    it('batches of structured events', async ({ bench, random }) => {
        await Workload.measure(
            bench,
            [100, 1000].map((count) => {
                const records = builds(count, random.fork(`batch ${count}`));
                const events = records.map(({ time, data, ...attributes }) => CloudEvent.make({ ...attributes, time: DateTime.makeUnsafe(time), data: Option.some(data) }));
                return [count, { records, events, json: encodeJson(records), protobuf: Result.getOrThrow(ProtobufFormat.batch.encode(events)) }] as const;
            }),
            (workload) => [
                workload('JsonFormat.batch.encode events', { work: ({ events }) => Result.getOrThrow(JsonFormat.batch.encode(events)), verify: (text, { records }) => assert.deepStrictEqual(decodeJson(text), records), cost: identity }),
                workload('JsonFormat.batch.decode events', { work: ({ json }) => Result.getOrThrow(JsonFormat.batch.decode(json)), verify: (events, { records }) => assert.deepStrictEqual<unknown>(received(events), records), digest: received, cost: identity }),
                workload('ProtobufFormat.batch.encode events', { work: ({ events }) => Result.getOrThrow(ProtobufFormat.batch.encode(events)), verify: (bytes, { records }) => assert.deepStrictEqual<unknown>(ProtobufFormat.batch.decode(bytes).pipe(Result.getOrThrow, received), records), cost: identity }),
                workload('ProtobufFormat.batch.decode events', { work: ({ protobuf }) => Result.getOrThrow(ProtobufFormat.batch.decode(protobuf)), verify: (events, { records }) => assert.deepStrictEqual<unknown>(received(events), records), digest: received, cost: identity }),
            ],
        );
    });

    it('JSON batch decoded from a byte stream', async ({ bench, random }) => {
        await Workload.measure(
            bench,
            [1000, 10_000].map((count) => {
                const records = builds(count, random.fork(`stream ${count}`));
                const bytes = new TextEncoder().encode(encodeJson(records));
                return [count, { records, chunks: Array.makeBy(Math.ceil(bytes.length / CHUNK), (index) => bytes.subarray(index * CHUNK, (index + 1) * CHUNK)) }] as const;
            }),
            (workload) => [
                workload('JsonFormat.decodeStream events', { work: ({ chunks }) => Effect.runPromise(JsonFormat.decodeStream(Stream.fromIterable(chunks)).pipe(Stream.runCollect)), verify: (events, { records }) => assert.deepStrictEqual<unknown>(received(events), records), digest: received, cost: identity }),
            ],
        );
    });
});
