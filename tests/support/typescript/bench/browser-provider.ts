import { Formatter, Record, Schema } from 'effect';
import { type BenchmarkProvider, inject } from 'vitest';
import { cdp } from 'vitest/browser';
import { sample } from '#/sampler';

// --- [TYPES] ---------------------------------------------------------------------------

declare module 'vitest' {
    interface ProvidedContext {
        readonly benchSmoke: boolean;
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SPAN = 10;

// --- [MODELS] --------------------------------------------------------------------------

const decodeMetrics = Schema.decodeUnknownSync(Schema.Struct({ metrics: Schema.Array(Schema.Struct({ name: Schema.String, value: Schema.Finite })) }));
const decodeSeconds = Schema.decodeUnknownSync(Schema.Struct({ layout_ns: Schema.Finite, style_ns: Schema.Finite, script_ns: Schema.Finite }).pipe(Schema.encodeKeys({ layout_ns: 'LayoutDuration', style_ns: 'RecalcStyleDuration', script_ns: 'ScriptDuration' })));

// --- [COMPOSITION] ---------------------------------------------------------------------

const provider: BenchmarkProvider = {
    run: async (group) => {
        const { results } = await sample(group, {
            smoke: inject('benchSmoke'),
            batchMs: 1,
            batches: {},
            format: (value) => Formatter.format(value, { ignoreToString: true }),
            probe: async ({ time, read }) => {
                const { result } = await time();
                const durations = await read(async (work) => {
                    const session = cdp();
                    const seconds = async () => decodeSeconds(Record.fromIterableWith(decodeMetrics(await session.send('Performance.getMetrics')).metrics, ({ name, value }) => [name, value]));
                    await session.send('Performance.enable');
                    const before = await seconds();
                    await work();
                    const after = await seconds();
                    await session.send('Performance.disable');
                    return Record.map(after, (value, name) => (value - before[name]) * 1e9);
                }, SPAN);
                return { result, metrics: Record.map(durations, (spent) => ({ samples: [spent], unit: 'ns', polarity: 'lower', budget: 'latency' }) as const) };
            },
        });
        return results;
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export default provider;
