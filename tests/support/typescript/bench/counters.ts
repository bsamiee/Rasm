import { pid } from 'node:process';
import { Ffi } from '@rasm/darwin/ffi';
import { CoreFoundation } from '@rasm/darwin/frameworks/core-foundation';
import { Processes } from '@rasm/darwin/processes';
import { Array, Cause, Effect, Layer } from 'effect';
import { Sampler } from '#/bench/sampler';

// --- [CONSTANTS] -----------------------------------------------------------------------

const P_CORE_FLOOR = 0.98;
const SAMPLES = 5;
const SPAN = 100;

// --- [COMPOSITION] ---------------------------------------------------------------------

const Counters = {
    probe:
        (subject: Parameters<Parameters<typeof Sampler.measure>[1]['probe']>[0]) =>
        <A, E, R>(timing: Effect.Effect<A, E, R>) =>
            Effect.gen(function* () {
                const processes = yield* Processes;
                const self = yield* processes.instance(pid);
                const read = Effect.map(processes.resourceUsage(self), ({ ri_instructions, ri_cycles, ri_pcycles }) => ({ instructions: ri_instructions, cycles: ri_cycles, performance: ri_pcycles }));
                const before = yield* read;
                const value = yield* timing;
                const after = yield* read;
                const pCoreRatio = Number(after.performance - before.performance) / Number(after.cycles - before.cycles);
                yield* !subject.cold && pCoreRatio < P_CORE_FLOOR ? Effect.fail(new Cause.UnknownError(pCoreRatio, `Benchmark ${subject.name} spent ${(pCoreRatio * 100).toFixed(1)}% of its cycles on performance cores, below ${P_CORE_FLOOR * 100}%`)) : Effect.void;
                const ops = subject.iteration === undefined ? subject.batch * SPAN : 1;
                const retired = Effect.fnUntraced(function* (cycle: typeof subject.cycle) {
                    const start = yield* read;
                    yield* Effect.promise(() => Promise.resolve(Sampler.repeat(cycle, ops)));
                    const end = yield* read;
                    return Number(end.instructions - start.instructions);
                });
                const work = retired(subject.cycle);
                const floor = retired(Sampler.empty(subject.cycle.mode));
                const samples = yield* subject.phase(Effect.forEach(Array.range(1, SAMPLES), () => Effect.zipWith(subject.iteration?.(work) ?? work, floor, (measured, empty) => Math.max(measured - empty, 0) / ops)));
                return [value, { host: { pCoreRatio }, metrics: { instructions: { samples, unit: 'count', polarity: 'lower' as const, budget: 'instructions' as const } } }] as const;
            }).pipe(Effect.provide(Layer.effect(Processes, Processes.make).pipe(Layer.provide(Layer.effect(CoreFoundation, CoreFoundation.make)), Layer.provide(Layer.effect(Ffi, Ffi.make))))),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Counters };
