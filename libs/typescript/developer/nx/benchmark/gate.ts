import { createHash } from 'node:crypto';
import { availableParallelism, cpus } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { arch, platform, versions } from 'node:process';
import { run } from '@rasm/process/child/run';
import { Array, Console, DateTime, Effect, FileSystem, Formatter, Function, Match, Option, pipe, Record, Schema, Stream, String, Struct } from 'effect';
import { Csv } from 'effect/encoding';
import { Policy } from '#/benchmark/policy';
import { Ratchet } from '#/benchmark/ratchet';
import { Suite } from '#/benchmark/suite';
import { NxError } from '#/errors';
import { executor } from '#/executor';
import { NxWorkspace } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DECISION_BY_STATUS = { regressed: 'revert', improved: 'keep', unchanged: 'unchanged', insufficient: 'insufficient' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const DecisionRow = Schema.Struct({
    timestamp: Schema.NonEmptyString,
    commit: Schema.NonEmptyString,
    base_commit: Schema.optionalKey(Schema.NonEmptyString),
    mode: Schema.Literals(['stored', 'paired']),
    ecosystem: Schema.NonEmptyString,
    suite: Schema.NonEmptyString,
    benchmark: Schema.NonEmptyString,
    metric: Schema.NonEmptyString,
    statistic: Schema.Literals(['median', 'p90']),
    unit: Schema.optionalKey(Schema.NonEmptyString),
    n: Schema.Int.check(Schema.isGreaterThanOrEqualTo(0)),
    baseline: Schema.Finite,
    candidate: Schema.Finite,
    delta_pct: Schema.Finite,
    lower_pct: Schema.optionalKey(Schema.Finite),
    upper_pct: Schema.optionalKey(Schema.Finite),
    p_value: Schema.optionalKey(Schema.Finite),
    q_value: Schema.optionalKey(Schema.Finite),
    decision: Schema.Literals(Record.values(DECISION_BY_STATUS)),
    reason: Schema.optionalKey(Schema.NonEmptyString),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const appendDecisions = Effect.fnUntraced(function* (ledger: string, rows: readonly (typeof DecisionRow.Type)[]) {
    const fs = yield* FileSystem.FileSystem;
    const existing = yield* Effect.map(NxWorkspace.read(ledger), Option.getOrElse(Function.constant('')));
    const headers = String.isEmpty(existing.trim());
    const header = Struct.keys(DecisionRow.fields).join('\t');
    yield* headers || existing.startsWith(`${header}\n`) ? Effect.void : Effect.fail(NxError.of({ _tag: 'Refused', detail: 'ledger columns differ from the benchmark decision schema' }, ledger));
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
        const preparation = createHash('sha256')
            .update(Formatter.formatJson({ platform, arch, node: versions.node, install }))
            .digest('hex');
        const folder = NxWorkspace.dataDirectory(root, 'bench', sha);
        const tree = join(folder, preparation);
        yield* Effect.when(
            Effect.gen(function* () {
                yield* fs.makeDirectory(folder, { recursive: true });
                const stage = yield* fs.makeTempDirectoryScoped({ directory: folder, prefix: '.prepare-' });
                const archive = join(stage, 'base.tar');
                const checkout = join(stage, 'tree');
                yield* fs.makeDirectory(checkout);
                yield* run(['git', 'archive', '--format=tar', '--output', archive, sha], { cwd: root });
                yield* run(['tar', '-xf', archive, '-C', checkout]);
                yield* Effect.forEach(Array.fromNullishOr(install), (argv) => run(argv, { cwd: checkout }), { discard: true });
                yield* fs.rename(checkout, tree).pipe(Effect.catch((error) => Effect.flatMap(fs.exists(tree), (exists) => (exists ? Effect.void : Effect.fail(error)))));
            }).pipe(Effect.scoped),
            Effect.map(fs.exists(tree), (ready) => !ready),
        );
        return { sha, tree };
    }),
    open: Effect.fnUntraced(function* ({
        root,
        ecosystem,
        suite,
        gpu,
        toolchain,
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
        readonly toolchain?: string | undefined;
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
        const commit = yield* run(['git', 'rev-parse', 'HEAD'], { cwd: root }).pipe(
            Effect.map(({ stdout }) => stdout.trim()),
            Effect.option,
        );
        const validate = Effect.fnUntraced(function* (measured: Suite, capture: boolean) {
            const capturedAt = DateTime.formatIso(yield* DateTime.now);
            const cpuModel = cpus()[0]?.model;
            const candidate = new Suite({
                ...measured,
                host: {
                    platform,
                    arch,
                    cpuCores: availableParallelism(),
                    capturedAt,
                    ...(cpuModel !== undefined && { cpuModel }),
                    ...(capture && Option.isSome(commit) && { commit: commit.value }),
                    ...(gpu !== undefined && { gpu }),
                    ...(toolchain !== undefined && { toolchain }),
                    ...measured.host,
                },
            });
            yield* capture && artifact !== undefined ? candidate.writeAtomic(artifact) : Effect.void;
            yield* Array.isReadonlyArrayNonEmpty(candidate.benchmarks) ? Effect.void : Effect.fail(NxError.of({ _tag: 'Missing', expected: 'benchmark entries' }, suite));
            const findings = [...(candidate.ecosystem === ecosystem && candidate.suite === suite ? [] : [`expected ${ecosystem}/${suite}, observed ${candidate.ecosystem}/${candidate.suite}`]), ...candidate.erroredEntries().map(({ benchmark, message }) => `${benchmark}: ${message}`)];
            return yield* Array.isReadonlyArrayNonEmpty(findings) ? Effect.fail(NxError.of({ _tag: 'Refused', detail: 'benchmarks errored, skipped or recorded no metrics', findings }, suite)) : Effect.succeed(candidate);
        });
        const evaluate = Effect.fnUntraced(function* (baseline: Suite, candidate: Suite, mode: 'stored' | 'paired') {
            const evaluation = policy.evaluateSuite(baseline, candidate, mode);
            const timestamp = DateTime.formatIso(yield* DateTime.now);
            const rows = evaluation.comparisons.map(({ benchmark, metric, statistic, unit, n, baselineMedian, candidateMedian, deltaRatio, lower, upper, pValue, qValue, status, reason }) => ({
                timestamp,
                commit: candidate.host?.commit ?? 'HEAD',
                ...(baseline.host?.commit && { base_commit: baseline.host.commit }),
                mode,
                ecosystem,
                suite,
                benchmark,
                metric,
                statistic,
                ...(unit !== undefined && { unit }),
                n,
                baseline: baselineMedian,
                candidate: candidateMedian,
                delta_pct: deltaRatio * 100,
                ...(lower !== undefined && { lower_pct: lower * 100 }),
                ...(upper !== undefined && { upper_pct: upper * 100 }),
                ...(pValue !== undefined && { p_value: pValue }),
                ...(qValue !== undefined && { q_value: qValue }),
                decision: DECISION_BY_STATUS[status],
                ...(reason !== undefined && { reason }),
            }));
            yield* Effect.forEach(evaluation.comparisons, (row) => Console.log(Policy.formatComparison(row)), { discard: true });
            yield* Effect.forEach(Option.all([Option.fromUndefinedOr(ledgerPath), Option.liftPredicate(rows, Array.isReadonlyArrayNonEmpty)]).pipe(Option.toArray), ([ledger, entries]) => appendDecisions(resolve(root, ledger), entries), { discard: true });
            yield* Policy.accept(evaluation, suite, mode);
        });
        const pathOf = (measured: Suite) =>
            directory === undefined
                ? undefined
                : Suite.resolvePath({
                      directory: resolve(root, directory),
                      ecosystem,
                      suite,
                      cpuCores: availableParallelism(),
                      ...(gpu !== undefined && { gpu }),
                      ...(toolchain !== undefined && { toolchain }),
                      ...measured.host,
                  });
        const check = Effect.fnUntraced(function* (measured: Suite) {
            const captured = yield* validate(measured, true);
            const candidate = captured.forGate('stored');
            const baselinePath = pathOf(candidate);
            return yield* Match.value({ file: baselinePath, updateBaseline, hasCounts: Array.isReadonlyArrayNonEmpty(candidate.benchmarks) }).pipe(
                Match.when({ file: Match.string, updateBaseline: true }, ({ file }) =>
                    Effect.gen(function* () {
                        yield* Array.isReadonlyArrayNonEmpty(candidate.benchmarks) ? Effect.void : Effect.fail(NxError.of({ _tag: 'Missing', expected: 'count metrics for baseline update' }, suite));
                        yield* Policy.accept(policy.evaluateSuite(candidate, candidate), suite, 'stored');
                        const { retained } = yield* new Ratchet({ root, force: reset, policy }).updateSuite(file, candidate);
                        yield* Console.log(`Recorded ${ecosystem} benchmark baseline ${file}${retained.length > 0 ? ` (retained prior samples: ${retained.join(', ')})` : ''}`);
                    }),
                ),
                Match.when({ file: Match.string }, ({ file, hasCounts }) =>
                    Effect.flatMap(
                        Suite.read(file),
                        Option.match({
                            onSome: (baseline) => evaluate(baseline, captured, 'stored'),
                            onNone: () => (hasCounts ? Effect.fail(NxError.of({ _tag: 'Missing', expected: 'committed count baseline, run -c update', searched: [file] }, suite)) : Effect.void),
                        }),
                    ),
                ),
                Match.orElse(() => Effect.void),
            );
        });
        return {
            required: (round: Suite, mode: 'stored' | 'paired') => policy.required(round, mode),
            compare: (baseline: Suite, measured: Suite) => Effect.all([validate(baseline, false), validate(measured, true)]).pipe(Effect.flatMap(([base, head]) => evaluate(base, head, 'paired'))),
            check,
            measure: Effect.fnUntraced(function* <E, R>(round: (index: number) => Effect.Effect<Suite, E, R>, minimum = 1) {
                const first = yield* round(0);
                const file = pathOf(first);
                const ready = yield* updateBaseline || file === undefined ? Effect.succeed(true) : FileSystem.FileSystem.use((fs) => fs.exists(file));
                const count = file === undefined ? minimum : Math.max(minimum, policy.required(first, 'stored'));
                const rest = ready && first.erroredEntries().length === 0 ? yield* Effect.forEach(Array.makeBy(count, (index) => index).slice(1), round) : [];
                return yield* rest.length === 0 ? check(first) : Suite.merge(Array.make(first, ...rest)).pipe(Effect.flatMap(check));
            }),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { BenchGate };
