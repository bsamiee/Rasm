import { pid } from 'node:process';
import { nodeProvider } from '@rasm/bench/provider';
import { BenchGate } from '@rasm/benchmark/gate';
import { Ffi } from '@rasm/darwin/ffi';
import { CoreFoundation } from '@rasm/darwin/frameworks/core-foundation';
import { Notifications } from '@rasm/darwin/notifications';
import { Processes } from '@rasm/darwin/processes';
import { Array, Effect, Layer, ManagedRuntime, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const SAMPLES = 5;
const SPAN = 100;

// --- [OPERATIONS] ----------------------------------------------------------------------

const spent = async <A>(work: () => Promise<A>) => {
    const usage = Processes.use((processes) => Effect.flatMap(processes.instance(pid), processes.resourceUsage));
    const before = await runtime.runPromise(usage);
    const value = await work();
    const after = await runtime.runPromise(usage);
    return { value, instructions: Number(after.ri_instructions - before.ri_instructions), pCoreRatio: Number(after.ri_pcycles - before.ri_pcycles) / Number(after.ri_cycles - before.ri_cycles) };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const runtime = Processes.make.pipe(Layer.effect(Processes), Layer.provide([Layer.effect(CoreFoundation, CoreFoundation.make), Layer.effect(Notifications, Notifications.make)]), Layer.provide(Layer.effect(Ffi, Ffi.make)), (layer) => ManagedRuntime.make(layer));

const provider = nodeProvider(async ({ time, read }) => {
    const { value, pCoreRatio } = await spent(time);
    await Effect.runPromise(BenchGate.resident(value.cold ? [] : [{ name: 'timing', shares: [pCoreRatio] }], '@rasm/bench-macos'));
    const samples = await Effect.runPromise(Effect.forEach(Array.range(1, SAMPLES), () => Effect.promise(() => read(async (work) => Struct.pick(await spent(work), ['instructions']), SPAN))));
    return { result: value.result, metrics: { instructions: { samples: Array.map(samples, Struct.get('instructions')), unit: 'count', polarity: 'lower', budget: 'instructions' }, p_core_ratio: { samples: [pCoreRatio], polarity: 'higher', budget: 'latency', sampling: 'context' } } };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default provider;
