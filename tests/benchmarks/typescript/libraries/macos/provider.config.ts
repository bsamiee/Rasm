import { pid } from 'node:process';
import { nodeProvider } from '@rasm/bench/provider';
import { BenchGate } from '@rasm/benchmark/gate';
import { Ffi } from '@rasm/darwin/ffi';
import { CoreFoundation } from '@rasm/darwin/frameworks/core-foundation';
import { Notifications } from '@rasm/darwin/notifications';
import { Processes } from '@rasm/darwin/processes';
import { Effect, Layer, ManagedRuntime, Option } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const usage = () => runtime.runPromise(Processes.use((processes) => Effect.flatMap(processes.instance(pid), processes.resourceUsage)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const runtime = Processes.make.pipe(Layer.effect(Processes), Layer.provide([Layer.effect(CoreFoundation, CoreFoundation.make), Layer.effect(Notifications, Notifications.make)]), Layer.provide(Layer.effect(Ffi, Ffi.make)), (layer) => ManagedRuntime.make(layer));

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
