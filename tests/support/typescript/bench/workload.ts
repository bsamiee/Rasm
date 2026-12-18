import { Data, identity, Option } from 'effect';
import type { BenchFnOptions, BenchResult, BenchRunOptions } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

class Workload<I> extends Data.Class<{ readonly run: (size: number, input: I) => Promise<BenchResult> }> {
    static readonly #projections = new WeakMap<object, { of(output: unknown): unknown }>();

    static readonly project = (fn: object, output: unknown): unknown => Option.getOrThrowWith(Option.fromUndefinedOr(Workload.#projections.get(fn)), () => new Error('Register the benchmark through Workload.measure, which verifies its output')).of(output);

    static readonly measure = async <Input>(
        bench: (name: string, options: BenchFnOptions, fn: () => unknown) => { readonly run: (options?: BenchRunOptions) => Promise<BenchResult> },
        inputs: readonly (readonly [size: number, input: Input])[],
        cases: (
            workload: <A>(
                name: string,
                spec: BenchFnOptions & {
                    readonly work: (input: Input) => A | PromiseLike<A>;
                    readonly verify: (output: A, input: Input) => void;
                    readonly digest?: (output: A, input: Input) => unknown;
                },
            ) => Workload<Input>,
        ) => readonly Workload<Input>[],
        options?: BenchRunOptions,
    ): Promise<void> => {
        const listed = cases(
            (name, { work, verify, digest = identity, ...hooks }) =>
                new Workload({
                    run: (size, input) => {
                        const fn = () => work(input);
                        Workload.#projections.set(fn, {
                            of: (output: Parameters<typeof verify>[0]) => {
                                verify(output, input);
                                return digest(output, input);
                            },
                        });
                        return bench(`${name} ${size}`, hooks, fn).run(options);
                    },
                }),
        );
        await globalThis.Array.fromAsync(listed, (workload) => globalThis.Array.fromAsync(inputs, ([size, input]) => workload.run(size, input)));
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Workload };
