import type { CDPSession } from '@vitest/browser-playwright';
import { Array, Formatter, Record, Schema } from 'effect';
import type { BenchmarkProvider } from 'vitest';
import { cdp } from 'vitest/browser';
import { sample } from '#/sampler';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSeconds = Schema.decodeUnknownSync(Schema.Struct({ layout_ns: Schema.Finite, style_ns: Schema.Finite, script_ns: Schema.Finite }).pipe(Schema.encodeKeys({ layout_ns: 'LayoutDuration', style_ns: 'RecalcStyleDuration', script_ns: 'ScriptDuration' })));

const provider: BenchmarkProvider = {
    run: async (group) => {
        const session: CDPSession = cdp();
        await session.send('Performance.enable');
        const { results } = await sample(group, {
            batchMs: 10,
            batches: {},
            digest: (value) => crypto.subtle.digest('SHA-256', new TextEncoder().encode(Formatter.format(value, { ignoreToString: true }))).then((digest) => new Uint8Array(digest).toHex()),
            counters: () => session.send('Performance.getMetrics').then(({ metrics }) => decodeSeconds(Record.fromIterableWith(metrics, ({ name, value }) => [name, value]))),
            probe: async ({ measure }) => {
                const { result, costs } = await measure();
                return { result, metrics: Record.fromIterableWith(['layout_ns', 'style_ns', 'script_ns'] as const, (name) => [name, { samples: Array.map(costs, (spent) => spent[name] * 1e9), unit: 'ns', polarity: 'lower', budget: 'latency' } as const]) };
            },
        });
        await session.send('Performance.disable');
        return results;
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export default provider;
