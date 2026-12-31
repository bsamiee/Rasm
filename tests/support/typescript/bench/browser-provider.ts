import type { CDPSession } from '@vitest/browser-playwright';
import { Array, Formatter, Record, Schema } from 'effect';
import type { BenchmarkProvider } from 'vitest';
import { cdp } from 'vitest/browser';
import { sample } from '#/sample';

// --- [VALUES] --------------------------------------------------------------------------

const DURATIONS = { layout_ns: 'LayoutDuration', style_ns: 'RecalcStyleDuration', script_ns: 'ScriptDuration' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSeconds = Schema.decodeUnknownSync(Schema.Struct(Record.map(DURATIONS, () => Schema.Finite)).pipe(Schema.encodeKeys(DURATIONS)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const provider: BenchmarkProvider = {
    run: async (group) => {
        const session: CDPSession = cdp();
        await using cleanup = new AsyncDisposableStack();
        await session.send('Performance.enable');
        cleanup.defer(async () => {
            await session.send('Performance.disable');
        });
        const { results } = await sample(group, {
            batchMs: 10,
            batches: {},
            digest: (value) => crypto.subtle.digest('SHA-256', new TextEncoder().encode(Formatter.format(value, { ignoreToString: true }))).then((digest) => new Uint8Array(digest).toHex()),
            counters: () => session.send('Performance.getMetrics').then(({ metrics }) => decodeSeconds(Record.fromIterableWith(metrics, ({ name, value }) => [name, value]))),
            probe: async ({ measure }) => {
                const { result, costs } = await measure();
                return { result, metrics: Record.map(DURATIONS, (_, name) => ({ samples: Array.map(costs, (reading) => reading[name] * 1e9), unit: 'ns' })) };
            },
        });
        return results;
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export default provider;
