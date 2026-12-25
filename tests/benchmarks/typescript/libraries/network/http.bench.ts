import { Workload } from '@rasm/bench/workload';
import { EventSource } from '@rasm/http/event-source';
import { Array, Effect, Stream } from 'effect';
import { Sse } from 'effect/encoding';
import { assert, describe, it } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const CHUNK = 1400;

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/http', () => {
    it('server-sent events split across chunks', async ({ bench, random }) => {
        await Workload.measure(
            bench,
            [1000, 10_000].map((count) => {
                const draw = random.fork(`events ${count}`);
                const events = Array.makeBy(count, (index) => ({ id: String(index), event: 'build.progress', data: `Step ${index} compiled component-${draw.int(0, 999)} at ${draw.int(0, 100)} percent` }));
                const text = events.map(({ id, event, data }) => `id: ${id}\nevent: ${event}\ndata: ${data}\n\n`).join('');
                return [count, { events, chunks: Array.makeBy(Math.ceil(text.length / CHUNK), (index) => text.slice(index * CHUNK, (index + 1) * CHUNK)) }] as const;
            }),
            (workload) => [
                workload('EventSource.parse events', {
                    work: ({ chunks }) => Effect.runSync(EventSource.parse(Stream.fromIterable(chunks)).pipe(Stream.runCollect)),
                    verify: (parsed, { events }) =>
                        assert.deepStrictEqual<unknown>(
                            parsed.map((item) => (Sse.Retry.is(item) ? item : { id: item.id, event: item.event, data: item.data })),
                            events,
                        ),
                }),
            ],
        );
    });
});
