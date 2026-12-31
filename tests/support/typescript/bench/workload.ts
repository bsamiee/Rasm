import { Effect, identity, UndefinedOr } from 'effect';
import type { BenchFnOptions, BenchRegistration, BenchRunOptions } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const verified = new WeakMap<object, { of(output: unknown): unknown }>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const effect = <Input>(
    bench: (name: string, options: BenchFnOptions, fn: () => unknown) => Pick<BenchRegistration<string>, 'run'>,
    inputs: readonly (readonly [size: number, input: Input])[],
    cases: (
        workload: <A>(
            name: string,
            spec: Pick<BenchFnOptions, 'afterEach'> & { readonly beforeEach?: (input: Input) => void | Promise<void>; readonly work: (input: Input) => A | PromiseLike<A>; readonly verify: (output: A, input: Input) => void; readonly digest?: (output: A, input: Input) => unknown },
        ) => Effect.Effect<void>,
    ) => readonly Effect.Effect<void>[],
    options?: BenchRunOptions,
) =>
    Effect.suspend(() =>
        Effect.all(
            cases((name, { work, verify, digest = identity, beforeEach, ...hooks }) =>
                Effect.forEach(
                    inputs,
                    ([size, input]) =>
                        Effect.promise(() => {
                            const fn = () => work(input);
                            verified.set(fn, {
                                of(output: Parameters<typeof verify>[0]) {
                                    verify(output, input);
                                    return digest(output, input);
                                },
                            });
                            return bench(`${name} ${size}`, { ...hooks, ...(beforeEach !== undefined && { beforeEach: () => beforeEach(input) }) }, fn).run(options);
                        }),
                    { discard: true },
                ),
            ),
            { discard: true },
        ),
    );

const Workload = {
    effect,
    measure: <Input>(...args: Parameters<typeof effect<Input>>) => Effect.runPromise(effect(...args)),
    stableOutput: (fn: object, output: unknown): unknown => UndefinedOr.getOrThrowWith(verified.get(fn), () => new Error('Register the benchmark through Workload to verify its output')).of(output),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Workload };
