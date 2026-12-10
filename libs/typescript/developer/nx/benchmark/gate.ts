import { resolve } from 'node:path';
import { run } from '@rasm/process/child/run';
import { Console, DateTime, Effect, Option, Schema } from 'effect';
import { Ledger } from '#/benchmark/ledger';
import { Policy } from '#/benchmark/policy';
import { Ratchet } from '#/benchmark/ratchet';
import { Suite } from '#/benchmark/suite';
import { NxError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DECISION_BY_STATUS = { regressed: 'revert', improved: 'keep', unchanged: 'unchanged' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const DecisionRow = Schema.Struct({
    timestamp: Schema.NonEmptyString,
    commit: Schema.NonEmptyString,
    suite: Schema.NonEmptyString,
    benchmark: Schema.NonEmptyString,
    metric: Schema.NonEmptyString,
    baseline: Schema.Finite,
    candidate: Schema.Finite,
    delta_pct: Schema.Finite,
    p_value: Schema.Finite,
    decision: Schema.Literals(['keep', 'revert', 'unchanged']),
    variable: Schema.String,
    notes: Schema.String,
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const compare = Effect.fnUntraced(function* ({ root, policy, baseline, candidate, ledgerPath }: { readonly root: string; readonly policy: Policy; readonly baseline: Suite; readonly candidate: Suite; readonly ledgerPath?: string | undefined }) {
    const evaluation = policy.evaluateSuite(baseline, candidate);
    yield* Effect.forEach(evaluation.comparisons, (row) => Console.log(Policy.formatComparison(row)), { discard: true });
    yield* Option.fromUndefinedOr(ledgerPath).pipe(
        Option.map(
            Effect.fnUntraced(function* (file) {
                const timestamp = DateTime.formatIso(yield* DateTime.now);
                const commit = yield* run(['git', 'rev-parse', '--short', 'HEAD'], { cwd: root }).pipe(
                    Effect.map(({ stdout }) => stdout.trim() || 'HEAD'),
                    Effect.orElseSucceed(() => 'HEAD'),
                );
                yield* Ledger.tsv(DecisionRow).append(
                    resolve(root, file),
                    evaluation.comparisons.map(({ benchmark, metric, baselineMedian, candidateMedian, deltaRatio, pValue, status, reason }) => ({
                        timestamp,
                        commit,
                        suite: candidate.suite,
                        benchmark,
                        metric,
                        baseline: baselineMedian,
                        candidate: candidateMedian,
                        delta_pct: deltaRatio * 100,
                        p_value: pValue,
                        decision: DECISION_BY_STATUS[status],
                        variable: candidate.ecosystem,
                        notes: reason === 'none' ? '' : reason,
                    })),
                );
            }),
        ),
        Effect.transposeOption,
    );
    return yield* Policy.accept(evaluation, candidate.suite);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const BenchGate = {
    compare,
    run: Effect.fnUntraced(function* ({
        root,
        policy,
        baselineFile,
        candidate,
        ledgerPath,
        updateBaseline = false,
        forceBaselineReset = false,
    }: {
        readonly root: string;
        readonly policy: Policy;
        readonly baselineFile: string;
        readonly candidate: Suite;
        readonly ledgerPath?: string | undefined;
        readonly updateBaseline?: boolean | undefined;
        readonly forceBaselineReset?: boolean | undefined;
    }) {
        return yield* updateBaseline
            ? new Ratchet({ root, force: forceBaselineReset, policy }).updateSuite(baselineFile, candidate).pipe(
                  Effect.tap(({ retained }) => Console.log(`Updated ${candidate.ecosystem} benchmark baseline ${baselineFile}${retained.length > 0 ? ` (retained prior jitter: ${retained.join(', ')})` : ''}`)),
                  Effect.asVoid,
              )
            : Suite.read(baselineFile).pipe(
                  Effect.flatMap((prior) => Effect.fromOption(prior, () => NxError.of({ _tag: 'Missing', expected: `${baselineFile} (record it with the baseline update configuration)` }, candidate.suite))),
                  Effect.flatMap((baseline) => compare({ root, policy, baseline, candidate, ledgerPath })),
                  Effect.asVoid,
              );
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { BenchGate };
