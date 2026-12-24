import { availableParallelism, cpus } from 'node:os';
import { basename, dirname, join } from 'node:path';
import { arch, platform } from 'node:process';
import { Array, Console, DateTime, Effect, FileSystem, Formatter, Function, Iterable, Number, pipe, Record, Schema, Struct } from 'effect';
import { BenchmarkError } from '#/errors';
import { Policy } from '#/policy';
import { Suite } from '#/suite';

// --- [TYPES] ---------------------------------------------------------------------------

const Report = Schema.Struct({ head: Suite, base: Schema.optionalKey(Suite), comparisons: Policy.Comparison.pipe(Schema.Array, Schema.optionalKey) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeReport = Schema.encodeSync(Report);

const BenchGate = {
    resident: (cases: readonly { readonly name: string; readonly shares: readonly number[] }[], subject: string) => {
        const floor = 0.98;
        const findings = cases.flatMap(({ name, shares }) => shares.filter((share) => !Number.between(share, { minimum: floor, maximum: 1 })).map((share) => `${name}: ${share}`));
        return Array.isReadonlyArrayNonEmpty(findings) ? Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: `P-core residency below ${floor * 100}%`, findings }, subject)) : Effect.void;
    },
    options: <const K extends keyof typeof Policy.thresholds>(defaults: Readonly<Record<K, number>>) => ({
        ...pipe(
            Policy.thresholds,
            Record.map(({ schema, description }) => Schema.optionalKey(schema).annotate({ description })),
            Struct.omit(Struct.keys(defaults)),
        ),
        ...Record.map(defaults, (fallback, name) => pipe(Policy.thresholds[name], ({ schema, description }) => schema.annotate({ description, default: fallback }).pipe(Schema.withDecodingDefaultKey<(typeof Policy.thresholds)[K]['schema']>(Effect.succeed(fallback))))),
    }),
    open: Effect.fnUntraced(function* (spec: { readonly ecosystem: string; readonly suite: string } & Partial<Record<'gpu' | 'toolchain' | 'artifact', string | undefined>> & ConstructorParameters<typeof Policy>[0]) {
        const { ecosystem, suite, gpu, toolchain, artifact, ...thresholds } = spec;
        const policy = yield* Policy.makeEffect(thresholds).pipe(Effect.mapError(BenchmarkError.from({ _tag: 'Refused', detail: 'benchmark thresholds fall outside their bounds' }, suite)));
        const stated = { ...(gpu !== undefined && { gpu }), ...(toolchain !== undefined && { toolchain }) };
        const validate = Effect.fnUntraced(function* (measured: Suite) {
            const cpuModel = cpus()[0]?.model;
            const stamped = new Suite({ ...measured, host: { platform, arch, cpuCores: availableParallelism(), capturedAt: DateTime.formatIso(yield* DateTime.now), ...(cpuModel !== undefined && { cpuModel }), ...stated, ...measured.host } });
            const findings = [
                ...(Array.isReadonlyArrayNonEmpty(stamped.benchmarks) ? [] : ['no benchmark entries']),
                ...(stamped.ecosystem === ecosystem && stamped.suite === suite ? [] : [`expected ${ecosystem}/${suite}, observed ${stamped.ecosystem}/${stamped.suite}`]),
                ...stamped.erroredEntries().map(({ benchmark, message }) => `${benchmark}: ${message}`),
            ];
            return yield* Array.isReadonlyArrayNonEmpty(findings) ? Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'benchmarks errored, skipped or recorded no metrics', findings }, suite)) : Effect.succeed(stamped);
        });
        const report = (contents: typeof Report.Type) =>
            artifact === undefined
                ? Effect.void
                : Effect.gen(function* () {
                      const fs = yield* FileSystem.FileSystem;
                      const folder = dirname(artifact);
                      const name = basename(artifact);
                      yield* fs.makeDirectory(folder, { recursive: true });
                      const staged = join(yield* fs.makeTempDirectoryScoped({ directory: folder, prefix: `.${name}-` }), name);
                      yield* fs.writeFileString(staged, `${Formatter.formatJson(encodeReport(contents), { space: 4 })}\n`);
                      yield* fs.rename(staged, artifact);
                  }).pipe(Effect.scoped);
        const compare = Effect.fnUntraced(function* (baseline: Suite, measured: Suite) {
            const [base, head] = yield* Effect.all([validate(baseline), validate(measured)]);
            const evaluation = policy.evaluateSuite(base, head);
            yield* Effect.forEach(evaluation.comparisons, (row) => Console.log(Policy.formatComparison(row)), { discard: true });
            yield* Effect.forEach(evaluation.added, (added) => Console.log(`${added}: ${base.host?.commit ?? 'the base'} measures no such case`), { discard: true });
            yield* report({ head, base, comparisons: evaluation.comparisons });
            return yield* Policy.accept(evaluation, suite);
        });
        return {
            publish: (measured: Suite) => Effect.tap(validate(measured), (head) => report({ head })),
            paired: Effect.fnUntraced(function* <S, E, R>({ base, head, minimum = 1, measure }: { readonly base: S & { readonly sha: string }; readonly head: S; readonly minimum?: number | undefined; readonly measure: (side: S, label: string) => Effect.Effect<Suite, E, R> }) {
                const visit = (pair: number) => {
                    const prior = measure(base, `base-${pair}`);
                    const next = measure(head, `head-${pair}`);
                    return pair % 2 === 0 ? Effect.all([prior, next]) : Effect.map(Effect.all([next, prior]), ([right, left]) => [left, right] as const);
                };
                const first = yield* visit(0);
                const rest = first.every((round) => round.erroredEntries().length === 0) ? yield* Effect.forEach(Iterable.drop(Iterable.makeBy(Function.identity, { length: Number.max(minimum, policy.required(first[1])) }), 1), visit) : [];
                const [baseRounds, headRounds] = Array.unzip(Array.make(first, ...rest));
                const [prior, measured] = yield* Effect.all([Suite.merge(baseRounds), Suite.merge(headRounds)]);
                return yield* compare(new Suite({ ...prior, host: { platform, arch, ...prior.host, commit: base.sha } }), measured);
            }),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { BenchGate };
