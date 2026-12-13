import { CloudEvent } from '@rasm/cloudevents/event';
import type { EventFormat } from '@rasm/cloudevents/format';
import { JsonFormat } from '@rasm/cloudevents/formats/json';
import { ProtobufFormat } from '@rasm/cloudevents/formats/protobuf';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, DateTime, Effect, Option, Record, Result, Stream, Struct } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BATCH_SIZES = Array.make(1, 1000);
const STREAM_SIZES = Array.make(1000, 100_000);
const CHUNK = 64 * 1024;
const FORMATS: Record.ReadonlyRecord<string, EventFormat<readonly CloudEvent[]>> = { json: JsonFormat.batch, protobuf: ProtobufFormat.batch };
const encoder = new TextEncoder();

// --- [OPERATIONS] ----------------------------------------------------------------------

const builds = (count: number, source: { readonly int: (minimum: number, maximum: number) => number }) =>
    Array.makeBy(count, (index) =>
        CloudEvent.make({
            id: `build-${index}`,
            source: '/ci/pipelines/release',
            type: 'com.example.build.completed',
            subject: `component-${source.int(0, 999)}`,
            time: DateTime.makeUnsafe(1_765_000_000_000 + index * 1000),
            datacontenttype: 'application/json',
            data: Option.some({ step: index, artifact: `component-${source.int(0, 999)}.tar`, percent: source.int(0, 100) }),
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/cloudevents', () => {
    it.for(Record.toEntries(FORMATS))('%s structured-mode batch codec', async ([format, codec], { bench, random }) => {
        const rows = Array.map(BATCH_SIZES, (count) => {
            const events = builds(count, random.fork(`batch-${format}-${count}`));
            const ids = events.map(Struct.get('id'));
            const wire = Result.getOrThrow(codec.encode(events));
            return [
                BenchmarkCase.sync(bench, `${format}.batch.encode ${count} events`, {
                    work: () => Result.getOrThrow(codec.encode(events)),
                    validate: (encoded) => assert.deepStrictEqual(Result.getOrThrow(codec.decode(encoded)).map(Struct.get('id')), ids),
                }),
                BenchmarkCase.sync(bench, `${format}.batch.decode ${count} events`, {
                    work: () => Result.getOrThrow(codec.decode(wire)),
                    validate: (decoded) => assert.deepStrictEqual(decoded.map(Struct.get('id')), ids),
                    fingerprint: (decoded) => decoded.map(({ id, subject, data }) => [id, subject, data]),
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });

    it('streaming JSON array decode', async ({ bench, random }) => {
        const rows = Array.map(STREAM_SIZES, (count) => {
            const bytes = encoder.encode(Result.getOrThrow(JsonFormat.batch.encode(builds(count, random.fork(`stream-${count}`)))));
            const chunks = Array.makeBy(Math.ceil(bytes.length / CHUNK), (index) => bytes.subarray(index * CHUNK, (index + 1) * CHUNK));
            return [
                BenchmarkCase.async(bench, `jsonFormat.decodeStream ${count} events`, {
                    work: () => Effect.runPromise(JsonFormat.decodeStream(Stream.fromIterable(chunks)).pipe(Stream.runCollect)),
                    validate: (decoded) =>
                        assert.deepStrictEqual(
                            decoded.map(Struct.get('id')),
                            Array.makeBy(count, (index) => `build-${index}`),
                        ),
                    fingerprint: (decoded) => decoded.map(({ id, subject, data }) => [id, subject, data]),
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });
});
