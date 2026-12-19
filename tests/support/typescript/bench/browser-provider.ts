import { Effect, Formatter, Record, Schema, Struct } from 'effect';
import type { BenchmarkProvider } from 'vitest';
import { cdp } from 'vitest/browser';
import { sample } from '#/sampler';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SPAN = 10;

// --- [MODELS] --------------------------------------------------------------------------

const decodeSeconds = Schema.decodeUnknownSync(Schema.Struct({ layout_ns: Schema.Finite, style_ns: Schema.Finite, script_ns: Schema.Finite }).pipe(Schema.encodeKeys({ layout_ns: 'LayoutDuration', style_ns: 'RecalcStyleDuration', script_ns: 'ScriptDuration' })));

// --- [COMPOSITION] ---------------------------------------------------------------------

const provider: BenchmarkProvider = {
    run: (group) =>
        sample(group, {
            batchMs: 1,
            batches: {},
            format: (value) => Formatter.format(value, { ignoreToString: true }),
            probe: async ({ time, read }) => {
                const { result } = await time();
                const durations = await read(async (work) => {
                    const session = cdp();
                    const seconds = () => session.send('Performance.getMetrics').then(({ metrics }) => decodeSeconds(Record.fromIterableWith(metrics, ({ name, value }) => [name, value])));
                    await session.send('Performance.enable');
                    await using measurement = new AsyncDisposableStack();
                    measurement.defer(async () => {
                        await session.send('Performance.disable');
                    });
                    const before = await seconds();
                    await Effect.promise(work).pipe(Effect.delay(1), Effect.runPromise);
                    const after = await seconds();
                    return Record.map(after, (value, name) => (value - before[name]) * 1e9);
                }, SPAN);
                return { result, metrics: Record.map(durations, (spent) => ({ samples: [spent], unit: 'ns', polarity: 'lower', budget: 'latency' }) as const) };
            },
        }).then(Struct.get('results')),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export default provider;
