import { join } from 'node:path';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Policy } from '@rasm/nx/benchmark/policy';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Array, Effect, Option, Schema } from 'effect';
import { Artifacts } from '#/executors/bench/artifacts';
import { mergeRounds } from '#/executors/bench/rounds';
import { Request } from '#/executors/run/request';

// --- [COMPOSITION] ---------------------------------------------------------------------

const bench = executor(
    Schema.Struct({
        ...Request.Options.fields,
        outputDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Directory relative to the workspace root where benchmark JSON output is written' }),
        suiteArtifactsDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Dedicated directory of provider-written Suite JSON artifacts, cleared before each round and checked against measured task coverage' }),
        baselinesDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Directory relative to the workspace root holding committed baseline JSON files' }),
        ecosystem: executor.defaulted(Schema.NonEmptyString, 'typescript', 'Ecosystem key under baselinesDir (typescript or metadata.host such as adobe)'),
        ledgerPath: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Optional TSV ledger file relative to the workspace root recording benchmark comparisons' }),
        rounds: executor.defaulted(Schema.Int.check(Schema.isGreaterThan(0)), 3, 'Number of fresh-process Vitest rounds merged into the sample distribution'),
        alpha: executor.defaulted(Policy.fields.alpha, 0.05, 'Two-sided Mann-Whitney U-test significance level'),
        minDeltaRatio: executor.defaulted(Policy.fields.minDeltaRatio, 0.05, 'Minimum relative median regression ratio for timing metrics'),
        noiseFloorNs: executor.defaulted(Policy.fields.noiseFloorNs, 500, 'Absolute nanosecond noise floor below which latency shifts are ignored'),
        tailRatio: executor.defaulted(Policy.fields.tailRatio, 0.1, 'Maximum tolerated P90 tail latency regression ratio'),
        allocTolerance: executor.defaulted(Policy.fields.allocTolerance, 0.05, 'Relative ceiling tolerance for allocation metrics'),
        allocToleranceBytes: executor.defaulted(Policy.fields.allocToleranceBytes, 0, 'Absolute byte ceiling tolerance for allocation metrics'),
        updateBaseline: executor.defaulted(Schema.Boolean, false, 'Writes candidate baseline through git show HEAD: ratchet validation when no regression is detected'),
        forceBaselineReset: executor.defaulted(Schema.Boolean, false, 'Overrides ratchet validation during baseline updates'),
        smoke: executor.defaulted(Schema.Boolean, false, 'Runs a single smoke round with BENCH_SMOKE=1 without baseline gating or updates'),
    }).annotate({
        description: 'Runs Vitest 5 benchmarks with raw sample retention, fresh-process round isolation, and @rasm/nx/benchmark statistical floor-guard gating',
    }),
    function* ({ config, projects, attachmentsDir, outputDir, suiteArtifactsDir, baselinesDir, ecosystem, ledgerPath, rounds, alpha, minDeltaRatio, noiseFloorNs, tailRatio, allocTolerance, allocToleranceBytes, updateBaseline, forceBaselineReset, smoke, __unparsed__: words }, { root, project, targetName = 'bench' }) {
        const suiteName = project.name.replace(/^@/u, '').replaceAll('/', '-');
        if (!smoke && updateBaseline && baselinesDir === undefined) {
            yield* NxError.of({ _tag: 'Missing', expected: 'baselinesDir for benchmark baseline update' }, project.name);
        }
        const artifactDirectory = Option.fromUndefinedOr(suiteArtifactsDir).pipe(Option.map((dir) => join(root, dir)));
        const request = Request.make({
            root,
            words,
            maxWorkers: 1,
            benchmarkArtifacts: Option.isSome(artifactDirectory),
            fullBenchmark: updateBaseline && !smoke,
            group: [{ id: `${project.name}:${targetName}`, options: { config, projects, benchmark: true, ...(attachmentsDir !== undefined && { attachmentsDir }) } }],
        });
        const roundResults = yield* Effect.forEach(
            Array.makeBy(smoke ? 1 : rounds, (index) => index),
            Effect.fnUntraced(function* () {
                yield* artifactDirectory.pipe(Option.map(Artifacts.clear), Effect.transposeOption);
                const outcome = yield* Request.fork(request, { BENCH_SMOKE: smoke ? '1' : '0' });
                const results = outcome.ok ? outcome.results : yield* NxError.of({ _tag: 'Refused', detail: outcome.error }, project.name);
                const { result } = yield* Effect.fromOption(
                    Array.findFirst(results, ({ task }) => task === request.group[0].id),
                    () => NxError.of({ _tag: 'Missing', expected: 'Vitest benchmark task result' }, suiteName),
                );
                if (!result.success) {
                    return yield* NxError.of({ _tag: 'Refused', detail: result.terminalOutput || 'Vitest benchmark failed' }, project.name);
                }
                const measured = new Suite({ ecosystem, suite: suiteName, benchmarks: result.benchmarks ?? [], ...(result.host !== undefined && { host: result.host }) });
                const candidate = yield* Option.match(artifactDirectory, {
                    onNone: () => Effect.succeed(measured),
                    onSome: (dir) => Artifacts.capture(dir, measured),
                });
                yield* Effect.forEach([...measured.erroredEntries(), ...candidate.erroredEntries()], ({ benchmark, message }) => NxError.of({ _tag: 'Refused', detail: message }, benchmark), { discard: true });
                return candidate;
            }),
        );
        const candidate = yield* mergeRounds(roundResults, ecosystem, suiteName);
        yield* Option.fromUndefinedOr(outputDir).pipe(
            Option.map((dir) => candidate.writeAtomic(join(root, dir, `${suiteName}.json`))),
            Effect.transposeOption,
        );
        const policy = new Policy({ alpha, minDeltaRatio, noiseFloorNs, tailRatio, allocTolerance, allocToleranceBytes });
        yield* Option.fromUndefinedOr(smoke ? undefined : baselinesDir).pipe(
            Option.map((dir) =>
                BenchGate.run({
                    root,
                    policy,
                    baselineFile: Suite.resolvePath({ directory: join(root, dir), ecosystem, suite: suiteName }),
                    candidate,
                    ledgerPath,
                    updateBaseline,
                    forceBaselineReset,
                }),
            ),
            Effect.transposeOption,
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
