import { availableParallelism, cpus } from 'node:os';
import { dirname, resolve } from 'node:path';
import { arch, platform } from 'node:process';
import { run } from '@rasm/process/child/run';
import { Array, Console, DateTime, Effect, FileSystem, Function, Option, pipe, Record, Schema, Stream, String, Struct } from 'effect';
import { Csv } from 'effect/encoding';
import { Policy } from '#/benchmark/policy';
import { Ratchet } from '#/benchmark/ratchet';
import { Suite } from '#/benchmark/suite';
import { NxError } from '#/errors';
import { executor } from '#/executor';
import { NxWorkspace } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DECISION_BY_STATUS = { regressed: 'revert', improved: 'keep', unchanged: 'unchanged' } as const;

// --- [MODELS] --------------------------------------------------------------------------

class DecisionRow extends Schema.Opaque<DecisionRow>()(
    Schema.Struct({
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
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const appendDecisions = Effect.fnUntraced(function* (ledger: string, rows: readonly DecisionRow[]) {
    const fs = yield* FileSystem.FileSystem;
    const existing = yield* Effect.map(NxWorkspace.read(ledger), Option.getOrElse(Function.constant('')));
    const headers = String.isEmpty(existing.trim());
    const encoded = yield* Stream.fromIterable(rows).pipe(Stream.pipeThroughChannel(Csv.encodeSchemaString(DecisionRow)({ delimiter: '\t', newline: '\n', headers })), Stream.mkString);
    yield* fs.makeDirectory(dirname(ledger), { recursive: true });
    yield* fs.writeFileString(ledger, `${headers || existing.endsWith('\n') ? '' : '\n'}${encoded}`, { flag: headers ? 'w' : 'a' });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const BenchGate = {
    options: <const K extends keyof typeof Policy.thresholds>(defaults: Readonly<Record<K, number>>) => ({
        baselinesDir: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Directory relative to the workspace root holding committed baseline JSON files by ecosystem, a run without it measuring ungated' }),
        ledgerPath: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'TSV ledger file relative to the workspace root recording benchmark comparisons' }),
        updateBaseline: executor.defaulted(Schema.Boolean, false, 'Writes candidate baseline through git show HEAD: ratchet validation when no regression is detected'),
        forceBaselineReset: executor.defaulted(Schema.Boolean, false, 'Overrides ratchet validation during baseline updates'),
        ...pipe(
            Policy.thresholds,
            Record.map(({ schema, description }) => Schema.optionalKey(schema).annotate({ description })),
            Struct.omit(Struct.keys(defaults)),
        ),
        ...Record.map(defaults, (fallback, name) => executor.defaulted(Policy.thresholds[name].schema, fallback, Policy.thresholds[name].description)),
    }),
    base: Effect.fnUntraced(function* ({ root, ref, install }: { readonly root: string; readonly ref: string; readonly install?: readonly [string, ...string[]] }) {
        const fs = yield* FileSystem.FileSystem;
        const sha = (yield* run(['git', 'merge-base', 'HEAD', ref], { cwd: root })).stdout.trim();
        const tree = NxWorkspace.dataDirectory(root, 'bench', sha);
        const archive = `${tree}.tar`;
        yield* (yield* fs.exists(tree))
            ? Effect.void
            : Effect.all([fs.makeDirectory(tree, { recursive: true }), run(['git', 'archive', '--format=tar', '--output', archive, sha], { cwd: root }), run(['tar', '-xf', archive, '-C', tree]), ...Array.fromNullishOr(install).map((argv) => run(argv, { cwd: tree }))], { discard: true }).pipe(
                  Effect.ensuring(Effect.ignore(fs.remove(archive, { force: true }))),
                  Effect.onError(() => Effect.ignore(fs.remove(tree, { recursive: true, force: true }))),
              );
        return { sha, tree };
    }),
    open: Effect.fnUntraced(function* ({
        root,
        ecosystem,
        suite,
        gpu,
        diagnostic = false,
        words = [],
        artifact,
        baselinesDir,
        ledgerPath,
        updateBaseline = false,
        forceBaselineReset = false,
        ...thresholds
    }: {
        readonly root: string;
        readonly ecosystem: string;
        readonly suite: string;
        readonly gpu?: string | undefined;
        readonly diagnostic?: boolean;
        readonly words?: readonly string[];
        readonly artifact?: string | undefined;
        readonly baselinesDir?: string | undefined;
        readonly ledgerPath?: string | undefined;
        readonly updateBaseline?: boolean;
        readonly forceBaselineReset?: boolean;
    } & ConstructorParameters<typeof Policy>[0]) {
        const directory = diagnostic ? undefined : baselinesDir;
        const refusals = [
            diagnostic && updateBaseline && NxError.of({ _tag: 'Refused', detail: 'a diagnostic benchmark run cannot update a baseline' }, suite),
            Array.isReadonlyArrayNonEmpty(words) && (directory !== undefined || updateBaseline) && NxError.of({ _tag: 'Refused', detail: 'a benchmark baseline covers one complete run, not a partial one with forwarded arguments', findings: words }, suite),
            updateBaseline && baselinesDir === undefined && NxError.of({ _tag: 'Missing', expected: 'baselinesDir for baseline updates' }, suite),
        ].filter((refusal) => refusal !== false);
        yield* Effect.forEach(refusals, Effect.fail);
        const policy = new Policy(thresholds);
        const reset = updateBaseline && forceBaselineReset;
        const baselineFile = Option.fromUndefinedOr(directory).pipe(Option.map((folder) => Suite.resolvePath({ directory: resolve(root, folder), ecosystem, suite, ...(gpu !== undefined && { gpu }) })));
        const stored = yield* baselineFile.pipe(
            Option.filter(() => !reset),
            Option.map(Suite.read),
            Effect.transposeOption,
            Effect.map(Option.flatten),
        );
        const commit = yield* run(['git', 'rev-parse', 'HEAD'], { cwd: root }).pipe(
            Effect.map(({ stdout }) => stdout.trim()),
            Effect.option,
        );
        const validate = Effect.fnUntraced(function* (measured: Suite) {
            const capturedAt = DateTime.formatIso(yield* DateTime.now);
            const cpuModel = cpus()[0]?.model;
            const candidate = new Suite({
                ...measured,
                host: { platform, arch, cpuCores: availableParallelism(), capturedAt, ...(cpuModel !== undefined && { cpuModel }), ...(Option.isSome(commit) && { commit: commit.value }), ...measured.host },
            });
            yield* Option.fromUndefinedOr(artifact).pipe(
                Option.map((file) => candidate.writeAtomic(file)),
                Effect.transposeOption,
                Effect.as(candidate.benchmarks),
                Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => NxError.of({ _tag: 'Missing', expected: 'benchmark entries' }, suite)),
            );
            const findings = candidate.erroredEntries().map(({ benchmark, message }) => `${benchmark}: ${message}`);
            return yield* Array.isReadonlyArrayNonEmpty(findings) ? Effect.fail(NxError.of({ _tag: 'Refused', detail: 'benchmarks errored, skipped or recorded no metrics', findings }, suite)) : Effect.succeed(candidate);
        });
        const evaluate = Effect.fnUntraced(function* (baseline: Suite, candidate: Suite) {
            const evaluation = policy.evaluateSuite(baseline, candidate);
            const timestamp = DateTime.formatIso(yield* DateTime.now);
            const rows = evaluation.comparisons.map(({ benchmark, metric, baselineMedian, candidateMedian, deltaRatio, pValue, status, reason }) => ({
                timestamp,
                commit: candidate.host?.commit ?? 'HEAD',
                suite,
                benchmark,
                metric,
                baseline: baselineMedian,
                candidate: candidateMedian,
                delta_pct: deltaRatio * 100,
                p_value: pValue,
                decision: DECISION_BY_STATUS[status],
                variable: ecosystem,
                notes: reason === 'none' ? '' : reason,
            }));
            yield* Effect.forEach(evaluation.comparisons, (row) => Console.log(Policy.formatComparison(row)), { discard: true });
            yield* Effect.forEach(Option.all([Option.fromUndefinedOr(ledgerPath), Option.liftPredicate(rows, Array.isReadonlyArrayNonEmpty)]).pipe(Option.toArray), ([ledger, entries]) => appendDecisions(resolve(root, ledger), entries), { discard: true });
            yield* Policy.accept(evaluation, suite);
        });
        const record = Effect.fnUntraced(function* (file: string, candidate: Suite) {
            const { retained } = yield* new Ratchet({ root, force: reset, policy }).updateSuite(file, candidate);
            yield* Console.log(`Recorded ${ecosystem} benchmark baseline ${file}${retained.length > 0 ? ` (retained prior jitter: ${retained.join(', ')})` : ''}`);
        });
        return {
            stored,
            compare: (baseline: Suite, measured: Suite) => Effect.flatMap(validate(measured), (candidate) => evaluate(baseline, candidate)),
            check: Effect.fnUntraced(function* (measured: Suite) {
                const candidate = yield* validate(measured);
                yield* Option.map(baselineFile, (file) =>
                    Option.match(stored, {
                        onNone: () => record(file, candidate),
                        onSome: (baseline) => (updateBaseline ? record(file, candidate) : evaluate(baseline, candidate)),
                    }),
                ).pipe(Effect.transposeOption);
            }),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { BenchGate };
