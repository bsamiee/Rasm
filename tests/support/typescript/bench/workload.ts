import { Data, Effect, identity, UndefinedOr } from 'effect';
import type { BenchFnOptions, BenchResult, BenchRunOptions } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

class Workload<I> extends Data.Class<{ readonly run: (size: number, input: I) => Promise<BenchResult> }> {
    static readonly #projections = new WeakMap<object, { of(output: unknown): unknown }>();
    static readonly stableOutput = (fn: object, output: unknown): unknown => UndefinedOr.getOrThrowWith(Workload.#projections.get(fn), () => new Error('Register the benchmark through Workload.measure, which verifies its output')).of(output);

    static readonly measure = async <Input>(
        bench: (name: string, options: BenchFnOptions, fn: () => unknown) => { readonly run: (options?: BenchRunOptions) => Promise<BenchResult> },
        inputs: readonly (readonly [size: number, input: Input])[],
        cases: (
            workload: <A>(
                name: string,
                spec: Pick<BenchFnOptions, 'afterEach'> & { readonly beforeEach?: (input: Input) => void | Promise<void>; readonly work: (input: Input) => A | PromiseLike<A>; readonly verify: (output: A, input: Input) => void; readonly digest?: (output: A, input: Input) => unknown },
            ) => Workload<Input>,
        ) => readonly Workload<Input>[],
        options?: BenchRunOptions,
    ): Promise<void> => {
        const workloads = cases(
            (name, { work, verify, digest = identity, beforeEach, ...hooks }) =>
                new Workload({
                    run: (size, input) => {
                        const fn = () => work(input);
                        Workload.#projections.set(fn, {
                            of(output: Parameters<typeof verify>[0]) {
                                verify(output, input);
                                return digest(output, input);
                            },
                        });
                        return bench(`${name} ${size}`, { ...hooks, ...(beforeEach !== undefined && { beforeEach: () => beforeEach(input) }) }, fn).run(options);
                    },
                }),
        );
        await Effect.runPromise(Effect.forEach(workloads, (workload) => Effect.forEach(inputs, ([size, input]) => Effect.promise(() => workload.run(size, input)), { discard: true }), { discard: true }));
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Workload };
