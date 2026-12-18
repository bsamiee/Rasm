import { dirname, join, resolve } from 'node:path';
import { arch, platform } from 'node:process';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { BenchGate } from '@rasm/benchmark/gate';
import { Suite } from '@rasm/benchmark/suite';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Match, Number, Option, Record, Result, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { Csv } from 'effect/encoding';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PAIRED_SAMPLES = 500;
const P_CORE_FLOOR = 0.98;
const INSTRUCTION_PROFILES: Record.ReadonlyRecord<string, 'counters' | 'instructions'> = { darwin: 'counters', linux: 'instructions' };
const CALLGRIND_CASE = /^case_(?<index>\d+)$/v;

// --- [MODELS] --------------------------------------------------------------------------

type Metric = Suite['benchmarks'][number]['metrics'][string];

const Counts = Schema.Literals(['alloc', 'counters', 'instructions']);
const Harness = Schema.Literals(['timing', ...Counts.literals, 'paired']);
const NonNeg = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const Samples = Schema.NonEmptyArray(NonNeg);
const Measurement = Schema.Tuple([NonNeg, NonNeg, Schema.Finite.check(Schema.isGreaterThan(0))]);
const CriterionSample = Schema.fromJsonString(
    Schema.Struct({ iters: Schema.NonEmptyArray(Schema.Int.check(Schema.isGreaterThan(0))), times: Schema.NonEmptyArray(Schema.Finite.check(Schema.isGreaterThan(0))) }).check(Schema.makeFilter(({ iters, times }) => iters.length === times.length || 'Criterion iteration and measurement counts differ')),
);
const CriterionId = Schema.fromJsonString(Schema.Struct({ full_id: Schema.NonEmptyString }));
const CallgrindSummary = Schema.fromJsonString(
    Schema.Struct({ id: Schema.String.check(Schema.isPattern(CALLGRIND_CASE)), profiles: Schema.Array(Schema.Struct({ tool: Schema.String, data: Schema.Struct({ total: Schema.Struct({ metrics: Schema.Struct({ Ir: Schema.Struct({ values: Schema.Struct({ new: Schema.Finite }) }) }) }) }) })) }),
);
const ALLOC_RULES = [
    ['alloc_count', 'ceiling', undefined, 'latency'],
    ['alloc_bytes', 'ceiling', 'bytes', 'latency'],
    ['realloc_count', 'ceiling', undefined, 'latency'],
    ['peak_bytes', 'ceiling', 'bytes', 'latency'],
    ['live_bytes', 'zero-tolerance', 'bytes'],
] as const;
const COUNTER_RULES = [
    ['instructions', 'instructions'],
    ['cycles', 'latency'],
    ['p_instructions', 'latency'],
    ['p_cycles', 'latency'],
    ['energy_nj', 'latency', 'nJ'],
    ['cache_misses', 'latency'],
    ['branch_misses', 'latency'],
] as const;
const NATIVE_RULES = { alloc: ALLOC_RULES, counters: COUNTER_RULES } as const satisfies Record.ReadonlyRecord<'alloc' | 'counters', readonly (readonly [string, Metric['budget'], (string | undefined)?, Metric['budget']?])[]>;
const NativeRows = Schema.Struct({
    name: Schema.NonEmptyString,
    digest: Schema.NonEmptyString,
    threads: Schema.Literals(['one', 'pool']),
    ...Struct.Record(
        [...ALLOC_RULES, ...COUNTER_RULES].map(([key]) => key),
        Schema.optionalKey(Samples),
    ),
}).pipe(Schema.NonEmptyArray, Schema.fromJsonString);
const decodeArtifact = Schema.decodeOption(Schema.fromJsonString(Schema.Struct({ reason: Schema.Literal('compiler-artifact'), target: Schema.Struct({ kind: Schema.Array(Schema.String) }), executable: Schema.NonEmptyString })));
const decodeMeasurements = Csv.decodeSchemaString(Measurement)();

// --- [OPERATIONS] ----------------------------------------------------------------------

const readJson = <S extends Schema.Top & { readonly DecodingServices: never }>(schema: S, file: string) => FileSystem.FileSystem.use((fs) => fs.readFileString(file)).pipe(Effect.flatMap(BenchmarkError.decode(schema, file)));
const globFiles = (pattern: string, directory: string) =>
    FileSystem.FileSystem.use((fs) => fs.glob(pattern, { root: directory })).pipe(
        Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => BenchmarkError.of({ _tag: 'Missing', expected: pattern }, directory)),
        Effect.map((files) => files.toSorted().map((file) => join(directory, file))),
    );
const wallEntry = (name: string, samples: Array.NonEmptyReadonlyArray<number>): Suite['benchmarks'][number] => ({ name, metrics: { wall_ns: { samples, unit: 'ns', polarity: 'lower', budget: 'latency' } } });
const buildBinary = (command: readonly [string, ...string[]], cwd: string) =>
    run([...command, '--no-run', '--message-format=json'], { cwd, stderr: 'inherit' }).pipe(
        Effect.flatMap(({ stdout }) =>
            Effect.fromOption(
                Array.findFirst(stdout.split('\n'), (line) =>
                    decodeArtifact(line).pipe(
                        Option.filter(({ target }) => target.kind.includes('bench')),
                        Option.map(Struct.get('executable')),
                    ),
                ),
                () => BenchmarkError.of({ _tag: 'Missing', expected: 'Cargo benchmark executable' }, cwd),
            ),
        ),
    );
const readCriterion = (directory: string) =>
    globFiles('**/new/sample.json', directory).pipe(
        Effect.flatMap(
            Effect.forEach((file) =>
                Effect.all([readJson(CriterionSample, file), readJson(CriterionId, join(dirname(file), 'benchmark.json'))]).pipe(Effect.flatMap(([{ iters, times }, { full_id }]) => BenchmarkError.decode(Samples, file)(Array.zipWith(times, iters, (t, n) => t / n)).pipe(Effect.map((s) => wallEntry(full_id, s))))),
            ),
        ),
    );
const listTango = (binary: string, cwd: string) => run([binary, 'list'], { cwd }).pipe(Effect.map(({ stdout }) => stdout.trim().split(/\r?\n/v).filter(String.isNonEmpty).toSorted()));

// --- [COMPOSITION] ---------------------------------------------------------------------

const bench = Object.assign(
    executor(
        Schema.Struct({
            cwd: Schema.NonEmptyString.annotate({ description: 'Cargo workspace root relative to the Nx workspace root' }),
            package: Schema.NonEmptyString.annotate({ description: 'Selected Cargo package' }),
            targets: Schema.NonEmptyArray(Schema.Struct({ name: Schema.NonEmptyString.check(Schema.isPattern(/^(?!\.{1,2}$)[^\/\\]+$/v)), profile: Harness })).annotate({ description: 'Benchmark targets with instrumented or timing harness profiles' }),
            outputDir: Schema.NonEmptyString.annotate({ description: 'Directory relative to the workspace root for fresh raw benchmark reports' }),
            profile: executor.defaulted(Schema.Literals([...Harness.literals, 'counts', 'smoke']), 'counts', 'Harness profile measured, counts running the count profiles of the host platform and smoke the timing targets once ungated'),
            pairedBaseline: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Tango binary relative to the workspace root measured as the paired base in place of the merge-base build' }),
            baseRef: executor.defaulted(Schema.NonEmptyString, 'origin/main', 'Ref whose merge base with HEAD a paired run builds as its base'),
            ...BenchGate.options({ alpha: 0.01, minDeltaRatio: 0.05, instructionMinDeltaRatio: 0.01, noiseFloorNs: 1, tailRatio: 0.1 }),
        }).annotate({ description: 'Runs isolated Criterion, allocation, counter, Callgrind, and merge-base paired Tango benchmarks with statistical regression gating' }),
        function* ({ cwd, package: pkg, targets, outputDir, profile, pairedBaseline, baseRef, __unparsed__, ...gating }, { root, project }) {
            const directory = resolve(root, cwd);
            const inherited = { cwd: directory, stdout: 'inherit' as const, stderr: 'inherit' as const };
            const fs = yield* FileSystem.FileSystem;
            const prefix = ['cargo', 'bench', '--locked', '--package', pkg] as const;
            const out = resolve(root, outputDir, profile);
            const held = profile === 'smoke' || (profile === 'paired' && !targets.some((target) => target.profile === 'paired')) ? 'timing' : profile;
            const modes: readonly (string | undefined)[] = held === 'counts' ? ['alloc', INSTRUCTION_PROFILES[platform]] : [held];
            const selected = targets.filter((target) => modes.includes(target.profile));
            yield* profile === 'paired' && Array.isReadonlyArrayNonEmpty(__unparsed__) ? Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'paired benchmark runs require fixed unfiltered arguments', findings: __unparsed__ }, project.name)) : Effect.void;
            yield* Array.isReadonlyArrayNonEmpty(selected) ? Effect.void : Effect.fail(BenchmarkError.of({ _tag: 'Missing', expected: `${profile} benchmark targets` }, project.name));
            const toolchain = yield* profile === 'smoke' ? Effect.undefined : Effect.map(run(['rustc', '--version'], { cwd: directory }), ({ stdout }) => stdout.trim());
            const openSuite = Effect.fnUntraced(function* ({ name, profile: targetProfile }: (typeof selected)[number]) {
                const suite = `${project.name}-${name}`;
                const folder = join(out, name);
                return { name, targetProfile, suite, folder, gate: yield* BenchGate.open({ root, project: project.data.root, ecosystem: 'rust', suite, toolchain, diagnostic: profile === 'smoke' || profile === 'paired', words: __unparsed__, artifact: join(folder, 'suite.json'), ...gating }) };
            });
            const suites = yield* Effect.forEach(selected, openSuite);
            const mergeBase = yield* Effect.cached(BenchGate.base({ root, ref: baseRef }).pipe(Effect.map(({ sha, tree }) => ({ sha, cwd: resolve(tree, cwd) }))));
            yield* fs.remove(out, { recursive: true, force: true });
            yield* fs.makeDirectory(out, { recursive: true });

            const runSuite = Effect.fnUntraced(function* ({ name, targetProfile, suite, folder, gate }: (typeof suites)[number]) {
                const command = [...prefix, '--bench', name] as const;
                const measured = (benchmarks: Suite['benchmarks'], commit?: string) => BenchmarkError.decode(Suite, folder)({ ecosystem: 'rust', suite, benchmarks, host: { platform, arch, ...(commit !== undefined && { commit }) } });
                yield* fs.makeDirectory(folder, { recursive: true });

                const runTango = Effect.fnUntraced(function* () {
                    const { baseline, sha } = yield* UndefinedOr.match(pairedBaseline, {
                        onUndefined: () => Effect.flatMap(mergeBase, (base) => Effect.map(buildBinary(command, base.cwd), (built) => ({ baseline: built, sha: base.sha }))),
                        onDefined: (binary) => Effect.succeed({ baseline: resolve(root, binary), sha: undefined }),
                    });
                    const candidate = yield* buildBinary(command, directory);
                    const [priorNames, candidateNames] = yield* Effect.all([listTango(baseline, directory), listTango(candidate, directory)]);
                    const dropped = Array.difference(priorNames, candidateNames);
                    yield* Array.isReadonlyArrayNonEmpty(dropped) ? Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'paired baseline benchmark coverage dropped', findings: dropped }, candidate)) : Effect.void;
                    const files = Array.intersection(priorNames, candidateNames).map((entry) => ({ entry, file: join(folder, `${entry.replaceAll('/', '-')}.csv`) }));
                    yield* Array.isReadonlyArrayNonEmpty(files) && new Set(files.map(Struct.get('file'))).size === files.length ? Effect.void : Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'no paired comparisons or colliding Tango CSV file names' }, candidate));
                    yield* run([candidate, 'compare', baseline, '--samples', `${PAIRED_SAMPLES}`, '--dump', folder], inherited);
                    const rate = (rows: Array.NonEmptyReadonlyArray<typeof Measurement.Type>, col: 0 | 1) => Array.map(rows, (row) => row[col] / row[2]);
                    const [oldRows, nextRows] = Array.unzip(
                        yield* Effect.forEach(files, ({ entry, file }) =>
                            fs.readFileString(file).pipe(
                                Effect.flatMap((raw) => Stream.make(raw).pipe(Stream.pipeThroughChannel(decodeMeasurements), Stream.runCollect)),
                                Effect.filterOrFail(
                                    (rows): rows is Array.NonEmptyArray<typeof Measurement.Type> => rows.length === PAIRED_SAMPLES && Array.isArrayNonEmpty(rows),
                                    ({ length }) => BenchmarkError.of({ _tag: 'Refused', detail: `expected ${PAIRED_SAMPLES} paired samples, observed ${length}` }, file),
                                ),
                                Effect.map((rows) => [wallEntry(entry, rate(rows, 0)), wallEntry(entry, rate(rows, 1))] as const),
                            ),
                        ),
                    );
                    yield* gate.compare(yield* measured(oldRows, sha), yield* measured(nextRows));
                });

                const runCriterionPaired = Effect.fnUntraced(function* () {
                    const { sha, cwd: baseCwd } = yield* mergeBase;
                    const [baseBin, headBin] = yield* Effect.all([buildBinary(command, baseCwd), buildBinary(command, directory)]);
                    const side = (binary: string, runCwd: string, label: string) => (round: number) =>
                        run([binary, '--bench'], { cwd: runCwd, env: { CRITERION_HOME: join(folder, `${label}-${round}`) }, stdout: 'inherit', stderr: 'inherit' }).pipe(Effect.andThen(readCriterion(join(folder, `${label}-${round}`))), Effect.flatMap(measured));
                    yield* gate.paired({ baseCommit: sha, base: side(baseBin, baseCwd, 'base'), head: side(headBin, directory, 'head') });
                });

                const runInstructions = Effect.fnUntraced(function* () {
                    const ids = yield* run([...prefix, '--bench', 'timing', '--', '--list'], { cwd: directory, stderr: 'inherit' }).pipe(Effect.map(({ stdout }) => Array.filterMap(stdout.split(/\r?\n/v), (line) => Result.fromNullishOr(/^(?<id>.+): benchmark$/v.exec(line)?.groups?.['id'], () => undefined))));
                    yield* run([...command, '--', ...__unparsed__], { ...inherited, env: { GUNGRAUN_HOME: folder, GUNGRAUN_SAVE_SUMMARY: 'json' } });
                    const decodeSummary = Effect.fnUntraced(function* (file: string) {
                        const { id, profiles } = yield* readJson(CallgrindSummary, file);
                        const entry = yield* Effect.fromOption(Array.get(ids, globalThis.Number(CALLGRIND_CASE.exec(id)?.groups?.['index'])), () => BenchmarkError.of({ _tag: 'Missing', expected: `timing case at ${id}` }, file));
                        const callgrind = yield* Effect.fromOption(
                            Array.findFirst(profiles, ({ tool }) => tool === 'Callgrind'),
                            () => BenchmarkError.of({ _tag: 'Missing', expected: 'Callgrind profile' }, file),
                        );
                        return { name: entry, metrics: { instructions: { samples: [callgrind.data.total.metrics.Ir.values.new], polarity: 'lower', budget: 'instructions', sampling: 'exact' } } } satisfies Suite['benchmarks'][number];
                    });
                    yield* gate.check(yield* measured(yield* Effect.forEach(yield* globFiles('**/summary.json', folder), decodeSummary)));
                });

                const runNative = Effect.fnUntraced(function* (mode: keyof typeof NATIVE_RULES) {
                    const json = join(folder, 'metrics.json');
                    const executable = yield* buildBinary(command, directory);
                    const round = Effect.fnUntraced(function* () {
                        yield* fs.remove(json, { force: true });
                        yield* run([executable, '--output', json, ...__unparsed__], inherited);
                        const decoded = (yield* readJson(NativeRows, json)).map(({ name: entry, digest, threads, ...values }) => ({
                            entry,
                            digest,
                            threads,
                            values,
                            ratio: Option.zipWith(Option.fromUndefinedOr(values.cycles), Option.fromUndefinedOr(values.p_cycles), (c, p) => Array.zipWith(p, c, (perf, all) => perf / all)),
                        }));
                        const low = decoded.filter(({ threads, ratio }) => threads === 'one' && Option.exists(ratio, (ratios) => ratios.some((share) => !Number.between(share, { minimum: P_CORE_FLOOR, maximum: 1 }))));
                        yield* Array.isReadonlyArrayNonEmpty(low) ? Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: `P-core residency below ${P_CORE_FLOOR}; counter measurements are invalid`, findings: Array.map(low, Struct.get('entry')) }, json)) : Effect.void;
                        return yield* measured(
                            decoded.map(({ entry, digest, threads, values, ratio }): Suite['benchmarks'][number] => {
                                const rules = NATIVE_RULES[mode].flatMap(([key, budget, unit, pooled]): readonly (readonly [string, Metric])[] => {
                                    const exact = mode === 'alloc' && threads === 'one' && (key === 'alloc_count' || key === 'alloc_bytes' || key === 'realloc_count');
                                    return UndefinedOr.match(values[key], { onUndefined: () => [], onDefined: (samples) => [[key, { samples, polarity: 'lower', budget: threads === 'pool' ? (pooled ?? budget) : budget, ...(exact && { sampling: 'exact' }), ...(unit !== undefined && { unit }) }]] });
                                });
                                return {
                                    name: entry,
                                    digest,
                                    metrics: Record.fromEntries([
                                        ...rules,
                                        ...ratio.pipe(
                                            Option.map((samples): readonly [string, Metric] => ['p_core_ratio', { samples, polarity: 'higher', budget: 'latency' }]),
                                            Option.toArray,
                                        ),
                                    ]),
                                };
                            }),
                        );
                    });
                    yield* gate.measure(round);
                });

                yield* Match.value({ profile, targetProfile }).pipe(
                    Match.when({ profile: 'smoke' }, () => Effect.asVoid(run([...command, '--', '--test', ...__unparsed__], inherited))),
                    Match.when({ targetProfile: 'paired' }, runTango),
                    Match.when({ profile: 'paired' }, runCriterionPaired),
                    Match.when({ targetProfile: 'instructions' }, runInstructions),
                    Match.when({ targetProfile: Match.is('alloc', 'counters') }, ({ targetProfile: mode }) => runNative(mode)),
                    Match.orElse(() => run([...command, '--', ...__unparsed__], { ...inherited, env: { CRITERION_HOME: folder } }).pipe(Effect.andThen(readCriterion(folder)), Effect.flatMap(measured), Effect.flatMap(gate.check))),
                );
            });
            yield* Effect.validate(suites, runSuite, { discard: true });
        },
    ),
    { Counts, Harness },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
