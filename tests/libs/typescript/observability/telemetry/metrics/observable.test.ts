import { assert, layer } from '@effect/vitest';
import { observableMetrics } from '@rasm/telemetry/metrics/observable';
import { Effect, Layer, Metric, Number, Ref } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const instruments = { 'pool.requests': { kind: 'counter', unit: '{request}' }, 'pool.connections': { kind: 'upDownCounter', unit: '{connection}' }, 'pool.wait': { kind: 'gauge', unit: 's' } } as const;

const snapshot = Effect.map(Metric.snapshot, (entries) => entries.map(({ id, attributes, state }) => ({ id, attributes, state })));

// --- [TESTS] ---------------------------------------------------------------------------

layer(
    Layer.sync(Metric.MetricRegistry, () => new Map()),
    { buildPerTest: true },
)('observableMetrics', (it) => {
    it.effect(
        'reads every value once for each snapshot, as the kind of its instrument',
        Effect.fnUntraced(function* () {
            const reads = yield* Ref.make(0);
            yield* Layer.build(
                observableMetrics(
                    instruments,
                    reads.pipe(
                        Ref.updateAndGet(Number.increment),
                        Effect.map((read) => [
                            ['pool.requests', read * 10],
                            ['pool.connections', 5 - read, { pool: 'primary' }],
                            ['pool.wait', read / 2],
                        ]),
                    ),
                ),
            );
            const initialReads = yield* Ref.get(reads);
            const expected = (read: number) => [
                { id: 'pool.requests', attributes: { unit: '{request}' }, state: { count: read * 10, incremental: true } },
                { id: 'pool.connections', attributes: { unit: '{connection}', pool: 'primary' }, state: { count: 5 - read, incremental: false } },
                { id: 'pool.wait', attributes: { unit: 's' }, state: { value: read / 2 } },
            ];
            assert.sameDeepMembers(yield* snapshot, expected(initialReads + 1));
            assert.sameDeepMembers(yield* snapshot, expected(initialReads + 2));
        }),
    );

    it.effect(
        'follows series that end, start, or have no value',
        Effect.fnUntraced(function* () {
            const pools = yield* Ref.make<Readonly<Record<string, number | undefined>>>({ primary: 1, replica: 2 });
            yield* Layer.build(
                observableMetrics(
                    instruments,
                    pools.pipe(
                        Ref.get,
                        Effect.map((connectionsByPool) => Object.entries(connectionsByPool).map(([pool, connections]) => ['pool.connections', connections, { pool }] as const)),
                    ),
                ),
            );
            const poolNames = Effect.map(snapshot, (entries) => entries.map(({ attributes }) => attributes?.['pool']));
            assert.sameMembers(yield* poolNames, ['primary', 'replica']);
            yield* Ref.set(pools, { primary: 1, replica: undefined, archive: 3 });
            yield* snapshot;
            yield* Ref.set(pools, { archive: 5, primary: 2 });
            assert.sameDeepMembers(
                (yield* snapshot).map(({ attributes, state }) => [attributes?.['pool'], state]),
                [
                    ['primary', { count: 2, incremental: false }],
                    ['archive', { count: 5, incremental: false }],
                ],
            );
        }),
    );

    it.effect(
        'leaves no series behind its scope',
        Effect.fnUntraced(function* () {
            const scopedSnapshot = yield* snapshot.pipe(Effect.provide(observableMetrics(instruments, Effect.succeed([['pool.wait', 1]]))));
            assert.lengthOf(scopedSnapshot, 1);
            assert.deepStrictEqual(yield* snapshot, []);
        }),
    );
});
