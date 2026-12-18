import { Policy } from '@rasm/benchmark/policy';
import { Sample } from '@rasm/benchmark/sample';
import { Array, Data, Function, identity, Option } from 'effect';
import { assert, type BenchFnOptions, type BenchResult, type BenchRunOptions } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const judge = (baseline: BenchResult, candidate: BenchResult, least: number, most: number): readonly string[] =>
    baseline.latency.samplesCount === 1 || candidate.latency.samplesCount === 1
        ? []
        : Option.match(Sample.of(baseline.latency.samples ?? []).ratioTo(Sample.of(candidate.latency.samples ?? []), Policy.defaults.alpha), {
              onNone: () => [`${candidate.name} and ${baseline.name} hold too few positive samples to compare`],
              onSome: ({ ratio, lower, upper }) => (least <= lower && upper <= most ? [] : [`${candidate.name} takes ${ratio.toFixed(2)} times ${baseline.name} (${lower.toFixed(2)} to ${upper.toFixed(2)}), expected ${least.toFixed(2)} to ${most.toFixed(2)}`]),
          });

// --- [MODELS] --------------------------------------------------------------------------

class Workload<I> extends Data.Class<{ readonly run: (size: number, input: I) => Promise<BenchResult>; readonly cost: ((size: number) => number) | undefined; readonly faster: { readonly than: Workload<I>; readonly by: (size: number) => number } | undefined }> {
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
                    readonly cost?: (size: number) => number;
                    readonly faster?: { readonly than: Workload<Input>; readonly by: (size: number) => number };
                },
            ) => Workload<Input>,
        ) => readonly Workload<Input>[],
        options?: BenchRunOptions,
    ): Promise<void> => {
        const chain = (workload: Workload<Input>): readonly Workload<Input>[] => [...Array.fromNullishOr(workload.faster).flatMap(({ than }) => chain(than)), workload];
        const listed = cases(
            (name, { work, verify, digest = identity, cost, faster, ...hooks }) =>
                new Workload({
                    cost,
                    faster,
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
        const results = new Map(await globalThis.Array.fromAsync(new Set(listed.flatMap(chain)), async (workload) => [workload, await globalThis.Array.fromAsync(inputs, async ([size, input]) => [size, await workload.run(size, input)] as const)] as const));
        const findings = [...results].flatMap(([{ cost, faster }, points]) => [
            ...(cost === undefined
                ? []
                : Array.window(points, 2).flatMap(([[small, baseline], [large, candidate]]) => {
                      const expected = cost(large) / cost(small);
                      const slack = Math.sqrt(large / small);
                      return judge(baseline, candidate, expected / slack, expected * slack);
                  })),
            ...Array.fromNullishOr(faster).flatMap(({ than, by }) => Array.zip(points, results.get(than) ?? []).flatMap(([[size, result], [, rival]]) => judge(result, rival, by(size), globalThis.Number.POSITIVE_INFINITY))),
        ]);
        Array.match(findings, { onEmpty: Function.constVoid, onNonEmpty: (refused) => assert.fail(refused.join('\n')) });
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Workload };
