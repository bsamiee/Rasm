import { availableParallelism, cpus } from 'node:os';
import { dirname, join, posix, resolve } from 'node:path';
import { arch, platform } from 'node:process';
import { run } from '@rasm/process/child/run';
import { Array, Console, DateTime, Effect, FileSystem, Function, Option, pipe, Record, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { Csv } from 'effect/encoding';
import { BenchmarkError } from '#/errors';
import { Policy } from '#/policy';
import { Ratchet } from '#/ratchet';
import { Suite } from '#/suite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DECISION_BY_STATUS = { regressed: 'revert', improved: 'keep', unchanged: 'unchanged', insufficient: 'insufficient' } as const;
const LEDGER_COLUMNS = ['timestamp', 'commit', 'base_commit', 'mode', 'ecosystem', 'suite', 'benchmark', 'metric', 'statistic', 'unit', 'n', 'baseline', 'candidate', 'delta_pct', 'lower_pct', 'upper_pct', 'p_value', 'q_value', 'decision', 'reason'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const defaulted = <S extends Schema.Top>(schema: S, fallback: S['Type'] & S['Rebuild']['Encoded'], description: string) => schema.annotate({ description, default: fallback }).pipe(Schema.withDecodingDefaultKey<S['Rebuild']>(Effect.succeed(fallback)));

const appendDecisions = Effect.fnUntraced(function* (ledger: string, rows: readonly (readonly string[])[]) {
    const fs = yield* FileSystem.FileSystem;
    const existing = yield* fs.readFileString(ledger).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('')));
    const empty = String.isEmpty(existing.trim());
    yield* empty || existing.startsWith(`${LEDGER_COLUMNS.join('\t')}\n`) ? Effect.void : Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'ledger columns differ from the benchmark decision schema' }, ledger));
    const encoded = yield* Stream.fromIterable(empty ? [LEDGER_COLUMNS, ...rows] : rows).pipe(Stream.pipeThroughChannel(Csv.encodeString({ delimiter: '\t', newline: '\n' })), Stream.mkString);
    yield* fs.makeDirectory(dirname(ledger), { recursive: true });
    yield* fs.writeFileString(ledger, `${empty || existing.endsWith('\n') ? '' : '\n'}${encoded}`, { flag: empty ? 'w' : 'a' });
});

const layout = (project: string) =>
    pipe(project.split(posix.sep), (segments) =>
        Array.findLastIndex(segments, (segment) => segment === 'benchmarks').pipe(
            Option.map((index) => posix.join(...Array.take(segments, index + 1))),
            Option.map((folder) => ({ baselines: posix.join(folder, 'baselines'), ledger: posix.join(folder, 'ledger', 'decision.tsv') })),
        ),
    );

const baselineFields = { updateBaseline: defaulted(Schema.Boolean, false, 'Writes candidate baseline through git show HEAD: ratchet validation when no regression is detected'), forceBaselineReset: defaulted(Schema.Boolean, false, 'Overrides ratchet validation during baseline updates') };

// --- [COMPOSITION] ---------------------------------------------------------------------

const BenchGate = {
    options: <const K extends keyof typeof Policy.thresholds>(defaults: Readonly<Record<K, number>>) => ({
        ...baselineFields,
        ...pipe(
            Policy.thresholds,
            Record.map(({ schema, description }) => Schema.optionalKey(schema).annotate({ description })),
            Struct.omit(Struct.keys(defaults)),
        ),
        ...Record.map(defaults, (fallback, name) => defaulted(Policy.thresholds[name].schema, fallback, Policy.thresholds[name].description)),
    }),
    configurations: { update: { updateBaseline: true }, 'update-force': { updateBaseline: true, forceBaselineReset: true } } satisfies Record.ReadonlyRecord<string, { readonly [Field in keyof typeof baselineFields]?: boolean }>,
    pnpmInstall: (root: string) => run(['pnpm', 'store', 'path'], { cwd: root }).pipe(Effect.map(({ stdout }) => ['pnpm', 'install', '--frozen-lockfile', '--offline', '--frozen-store', '--store-dir', stdout.trim()] as const)),
    base: Effect.fnUntraced(function* ({ root, ref, install }: { readonly root: string; readonly ref: string; readonly install?: readonly [string, ...string[]] }) {
        const fs = yield* FileSystem.FileSystem;
        const sha = (yield* run(['git', 'merge-base', '--', 'HEAD', ref], { cwd: root })).stdout.trim();
        const held = yield* fs.makeTempDirectoryScoped({ prefix: 'bench-base-' });
        const tree = join(held, 'tree');
        yield* fs.makeDirectory(tree);
        yield* run(['git', '-c', 'core.splitIndex=false', `--work-tree=${tree}`, 'read-tree', '-m', '-u', '--no-sparse-checkout', '--no-recurse-submodules', sha], { cwd: root, env: { GIT_INDEX_FILE: join(held, 'index') } });
        yield* UndefinedOr.match(install, { onUndefined: () => Effect.void, onDefined: (argv) => Effect.asVoid(run(argv, { cwd: tree })) });
        return { sha, tree };
    }),
    paired: Effect.fnUntraced(function* <E, R>({ base, head, required, baseCommit }: Readonly<Record<'base' | 'head', (index: number) => Effect.Effect<Suite, E, R>>> & { readonly required: (round: Suite) => number; readonly baseCommit?: string | undefined }) {
        const measure = (pair: number) => (pair % 2 === 0 ? Effect.all([base(pair), head(pair)]) : Effect.map(Effect.all([head(pair), base(pair)]), ([right, left]) => [left, right] as const));
        const first = yield* measure(0);
        const rest = first.every((round) => round.erroredEntries().length === 0) ? yield* Effect.forEach(Array.makeBy(required(first[1]), Function.identity).slice(1), measure) : [];
        const [baseRounds, headRounds] = Array.unzip(Array.make(first, ...rest));
        const [mergedBase, mergedHead] = yield* Effect.all([Suite.merge(baseRounds), Suite.merge(headRounds)]);
        return { base: baseCommit === undefined ? mergedBase : new Suite({ ...mergedBase, host: { platform, arch, ...mergedBase.host, commit: baseCommit } }), head: mergedHead };
    }),
    layout,
    open: Effect.fnUntraced(function* (
        spec: { readonly root: string; readonly project: string; readonly ecosystem: string; readonly suite: string } & Partial<Record<'gpu' | 'toolchain' | 'artifact', string | undefined> & Record<'diagnostic' | 'updateBaseline' | 'forceBaselineReset', boolean> & { readonly words: readonly string[] }> &
            ConstructorParameters<typeof Policy>[0],
    ) {
        const { root, project, ecosystem, suite, gpu, toolchain, diagnostic = false, words = [], artifact, updateBaseline = false, forceBaselineReset = false, ...thresholds } = spec;
        const folders = layout(project);
        const directory = diagnostic ? undefined : folders.pipe(Option.map(Struct.get('baselines')), Option.getOrUndefined);
        const refusals = [
            diagnostic && updateBaseline && BenchmarkError.of({ _tag: 'Refused', detail: 'a diagnostic benchmark run cannot update a baseline' }, suite),
            Array.isReadonlyArrayNonEmpty(words) && (directory !== undefined || updateBaseline) && BenchmarkError.of({ _tag: 'Refused', detail: 'a benchmark baseline covers one complete run, not a partial one with forwarded arguments', findings: words }, suite),
            updateBaseline && Option.isNone(folders) && BenchmarkError.of({ _tag: 'Missing', expected: 'a benchmarks folder holding the project, for baseline updates', searched: [project] }, suite),
        ].filter((r) => r !== false);
        yield* Effect.forEach(refusals, Effect.fail);
        const policy = new Policy(thresholds);
        const hostOverrides = { ...(gpu !== undefined && { gpu }), ...(toolchain !== undefined && { toolchain }) };
        const commit = yield* run(['git', 'rev-parse', 'HEAD'], { cwd: root }).pipe(
            Effect.map(({ stdout }) => stdout.trim()),
            Effect.option,
        );
        const validate = Effect.fnUntraced(function* (measured: Suite, capture: boolean) {
            const cpuModel = cpus()[0]?.model;
            const candidate = new Suite({ ...measured, host: { platform, arch, cpuCores: availableParallelism(), capturedAt: DateTime.formatIso(yield* DateTime.now), ...(cpuModel !== undefined && { cpuModel }), ...(capture && Option.isSome(commit) && { commit: commit.value }), ...hostOverrides, ...measured.host } });
            yield* capture && artifact !== undefined ? candidate.writeAtomic(artifact) : Effect.void;
            yield* Array.isReadonlyArrayNonEmpty(candidate.benchmarks) ? Effect.void : Effect.fail(BenchmarkError.of({ _tag: 'Missing', expected: 'benchmark entries' }, suite));
            const findings = [...(candidate.ecosystem === ecosystem && candidate.suite === suite ? [] : [`expected ${ecosystem}/${suite}, observed ${candidate.ecosystem}/${candidate.suite}`]), ...candidate.erroredEntries().map(({ benchmark, message }) => `${benchmark}: ${message}`)];
            return yield* Array.isReadonlyArrayNonEmpty(findings) ? Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'benchmarks errored, skipped or recorded no metrics', findings }, suite)) : Effect.succeed(candidate);
        });
        const evaluate = Effect.fnUntraced(function* (baseline: Suite, candidate: Suite, mode: 'stored' | 'paired') {
            const evaluation = policy.evaluateSuite(baseline, candidate, mode);
            const timestamp = DateTime.formatIso(yield* DateTime.now);
            const prefix = [timestamp, candidate.host?.commit ?? 'HEAD', baseline.host?.commit ?? '', mode, ecosystem, suite];
            const percent = UndefinedOr.map((ratio: number) => ratio * 100);
            const rows = evaluation.comparisons.map((r) => [...prefix, r.benchmark, r.metric, r.statistic, r.unit, r.n, r.baselineMedian, r.candidateMedian, r.deltaRatio * 100, percent(r.lower), percent(r.upper), r.pValue, r.qValue, DECISION_BY_STATUS[r.status], r.reason].map((value) => `${value ?? ''}`));
            yield* Effect.forEach(evaluation.comparisons, (row) => Console.log(Policy.formatComparison(row)), { discard: true });
            yield* Option.isSome(folders) && Array.isReadonlyArrayNonEmpty(rows) ? appendDecisions(resolve(root, folders.value.ledger), rows) : Effect.void;
            yield* Policy.accept(evaluation, suite, mode);
        });
        const pathOf = (measured: Suite) => (directory === undefined ? undefined : Suite.resolvePath({ directory: resolve(root, directory), ecosystem, suite, cpuCores: availableParallelism(), ...hostOverrides, ...measured.host }));
        const compare = (baseline: Suite, measured: Suite) => Effect.all([validate(baseline, false), validate(measured, true)]).pipe(Effect.flatMap(([base, head]) => evaluate(base, head, 'paired')));
        const check = Effect.fnUntraced(function* (measured: Suite) {
            const captured = yield* validate(measured, true);
            const candidate = captured.forGate('stored');
            const hasCounts = Array.isReadonlyArrayNonEmpty(candidate.benchmarks);
            return yield* UndefinedOr.match(pathOf(candidate), {
                onUndefined: () => Effect.void,
                onDefined: (file) =>
                    updateBaseline
                        ? Effect.andThen(hasCounts ? Effect.void : Effect.fail(BenchmarkError.of({ _tag: 'Missing', expected: 'count metrics for baseline update' }, suite)), Policy.accept(policy.evaluateSuite(candidate, candidate), suite, 'stored')).pipe(
                              Effect.andThen(new Ratchet({ root, force: forceBaselineReset, policy }).updateSuite(file, candidate)),
                              Effect.flatMap(({ retained }) => Console.log(`Recorded ${ecosystem} benchmark baseline ${file}${retained.length > 0 ? ` (retained prior samples: ${retained.join(', ')})` : ''}`)),
                          )
                        : Suite.read(file).pipe(
                              Effect.flatMap(
                                  Option.match({ onSome: (baseline) => evaluate(baseline, captured, 'stored'), onNone: () => (hasCounts ? Effect.fail(BenchmarkError.of({ _tag: 'Missing', expected: `committed count baseline, recorded by \`${Policy.recording(suite)}\``, searched: [file] }, suite)) : Effect.void) }),
                              ),
                          ),
            });
        });
        return {
            required: (round: Suite, mode: 'stored' | 'paired') => policy.required(round, mode),
            compare,
            check,
            measure: Effect.fnUntraced(function* <E, R>(round: (index: number) => Effect.Effect<Suite, E, R>, minimum = 1) {
                const first = yield* round(0);
                const file = pathOf(first);
                const ready = yield* updateBaseline || file === undefined ? Effect.succeed(true) : FileSystem.FileSystem.use((fs) => fs.exists(file));
                const count = file === undefined ? minimum : Math.max(minimum, policy.required(first, 'stored'));
                const rest = ready && first.erroredEntries().length === 0 ? yield* Effect.forEach(Array.makeBy(count, Function.identity).slice(1), round) : [];
                return yield* rest.length === 0 ? check(first) : Suite.merge(Array.make(first, ...rest)).pipe(Effect.flatMap(check));
            }),
            paired: <E, R>({ minimum = 1, ...sides }: Omit<Parameters<typeof BenchGate.paired<E, R>>[0], 'required'> & { readonly minimum?: number | undefined }) =>
                BenchGate.paired({ ...sides, required: (round) => Math.max(minimum, policy.required(round, 'paired')) }).pipe(Effect.flatMap(({ base, head }) => compare(base, head))),
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { BenchGate };
