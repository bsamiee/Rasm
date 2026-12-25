import { pid } from 'node:process';
import { nodeProvider } from '@rasm/bench/provider';
import { BenchGate } from '@rasm/benchmark/gate';
import { Processes } from '@rasm/darwin/processes';
import { Effect, ManagedRuntime, Option } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const usage = () => runtime.runPromise(Processes.use((processes) => Effect.flatMap(processes.instance(pid), processes.resourceUsage)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const runtime = ManagedRuntime.make(Processes.layer);

const provider = nodeProvider(
    Option.some(() => usage().then(({ ri_instructions }) => Number(ri_instructions))),
    async ({ cold, measure }) => {
        const before = await usage();
        const pass = await measure();
        const after = await usage();
        const share = Number(after.ri_pcycles - before.ri_pcycles) / Number(after.ri_cycles - before.ri_cycles);
        await Effect.runPromise(BenchGate.resident(cold ? [] : [{ name: 'timing', shares: [share] }], '@rasm/bench-macos'));
        return { ...pass, metrics: { p_core_ratio: { samples: [share], polarity: 'higher', budget: 'latency', sampling: 'context' } } };
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export default provider;
