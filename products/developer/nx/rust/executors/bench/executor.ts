import { delimiter, dirname, join, resolve } from 'node:path';
import process, { arch, platform } from 'node:process';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { BenchGate } from '@rasm/benchmark/gate';
import { Suite } from '@rasm/benchmark/suite';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Match, Number, Option, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { getBaseRef } from 'nx/src/utils/command-line-utils';

// --- [CONSTANTS] -----------------------------------------------------------------------

const P_CORE_FLOOR = 0.98;
const INSTRUCTION_PROFILES: Record.ReadonlyRecord<string, 'counters' | 'instructions'> = { darwin: 'counters', linux: 'instructions' };
const CALLGRIND_CASE = /^case_(?<index>\d+)$/v;

// --- [MODELS] --------------------------------------------------------------------------

type Metric = Suite['benchmarks'][number]['metrics'][string];

const Harness = Schema.Literals(['timing', 'counters', 'instructions', 'smoke']);
const NonNeg = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
const Samples = Schema.NonEmptyArray(NonNeg);
const CriterionSample = Schema.fromJsonString(
    Schema.Struct({ iters: Schema.NonEmptyArray(Schema.Int.check(Schema.isGreaterThan(0))), times: Schema.NonEmptyArray(Schema.Finite.check(Schema.isGreaterThan(0))) }).check(Schema.makeFilter(({ iters, times }) => iters.length === times.length || 'Criterion iteration and measurement counts differ')),
);
const CriterionId = Schema.fromJsonString(Schema.Struct({ full_id: Schema.NonEmptyString }));
const CallgrindSummary = Schema.fromJsonString(
    Schema.Struct({ id: Schema.String.check(Schema.isPattern(CALLGRIND_CASE)), profiles: Schema.Array(Schema.Struct({ tool: Schema.String, data: Schema.Struct({ total: Schema.Struct({ metrics: Schema.Struct({ Ir: Schema.Struct({ values: Schema.Struct({ new: Schema.Finite }) }) }) }) }) })) }),
);
const CargoMetadata = Schema.fromJsonString(Schema.Struct({ build_directory: Schema.NonEmptyString }));
const COUNTER_RULES = [
    ['instructions', 'instructions'],
    ['cycles', 'latency'],
    ['p_instructions', 'latency'],
    ['p_cycles', 'latency'],
    ['energy_nj', 'latency', 'nJ'],
    ['cache_misses', 'latency'],
    ['branch_misses', 'latency'],
] as const satisfies readonly (readonly [string, Metric['budget'], string?])[];
const NativeRows = Schema.Struct({ name: Schema.NonEmptyString, digest: Schema.NonEmptyString, threads: Schema.Literals(['one', 'pool']), ...Struct.Record([...COUNTER_RULES.map(([key]) => key), 'wall_ns'], Schema.optionalKey(Samples)) }).pipe(Schema.NonEmptyArray, Schema.fromJsonString);
const decodeArtifact = Schema.decodeOption(Schema.fromJsonString(Schema.Struct({ reason: Schema.Literal('compiler-artifact'), target: Schema.Struct({ kind: Schema.Array(Schema.String) }), executable: Schema.NonEmptyString })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const readJson = <S extends Schema.Top & { readonly DecodingServices: never }>(schema: S, file: string) => FileSystem.FileSystem.use((fs) => fs.readFileString(file)).pipe(Effect.flatMap(BenchmarkError.decode(schema, file)));
const globFiles = (pattern: string, directory: string) =>
    FileSystem.FileSystem.use((fs) => fs.glob(pattern, { root: directory })).pipe(
        Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => BenchmarkError.of({ _tag: 'Missing', expected: pattern }, directory)),
        Effect.map((files) => files.toSorted().map((file) => join(directory, file))),
    );
const wallEntry = (name: string, samples: Array.NonEmptyReadonlyArray<number>): Suite['benchmarks'][number] => ({ name, metrics: { wall_ns: { samples, unit: 'ns', polarity: 'lower', budget: 'latency' } } });

// --- [COMPOSITION] ---------------------------------------------------------------------

const bench = Object.assign(
    executor(
        Schema.Struct({
            cwd: Schema.NonEmptyString.annotate({ description: 'Cargo workspace root relative to the Nx workspace root' }),
            package: Schema.NonEmptyString.annotate({ description: 'Selected Cargo package' }),
            targets: Schema.NonEmptyArray(Schema.Struct({ name: Schema.NonEmptyString.check(Schema.isPattern(/^(?!\.{1,2}$)[^\/\\]+$/v)), profile: Harness })).annotate({ description: 'Benchmark targets with the harness profile each one runs' }),
            outputDir: Schema.NonEmptyString.annotate({ description: 'Directory relative to the workspace root where each suite report is written' }),
            profile: Schema.optionalKey(Harness).annotate({ description: 'Harness profile run alone, smoke running each case once with no comparison; absent runs paired timing and the counter profile of the host platform' }),
            base: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Ref whose merge base with HEAD the run measures against, defaulting to the nx.json base' }),
            ...BenchGate.options({ alpha: 0.01, minDeltaRatio: 0.05, instructionMinDeltaRatio: 0.01, noiseFloorNs: 1, tailRatio: 0.1 }),
        }).annotate({ description: 'Runs Criterion, counter, and Callgrind benchmarks in each of the merge-base and head trees and compares the two sides with @rasm/benchmark statistics' }),
        function* ({ cwd, package: pkg, targets, outputDir, profile, base, __unparsed__, ...gating }, context) {
            const { root, project, nxJsonConfiguration } = context;
            const directory = resolve(root, cwd);
            const fs = yield* FileSystem.FileSystem;
            const reports = resolve(root, outputDir);
            const modes: readonly (typeof Harness.Type)[] = UndefinedOr.match(profile, { onUndefined: () => ['timing', ...Array.fromNullishOr(INSTRUCTION_PROFILES[platform])], onDefined: Array.of });
            const selected = targets.filter((target) => modes.includes(target.profile));
            yield* Array.isReadonlyArrayNonEmpty(selected) ? Effect.void : Effect.fail(BenchmarkError.of({ _tag: 'Missing', expected: `${modes.join(', ')} benchmark targets` }, project.name));
            const toolchain = yield* profile === 'smoke' ? Effect.undefined : Effect.map(run(['rustc', '--version'], { cwd: directory }), ({ stdout }) => stdout.trim());
            const scratch = yield* fs.makeTempDirectoryScoped({ prefix: 'bench-rust-' });
            const suites = yield* Effect.forEach(
                selected,
                Effect.fnUntraced(function* ({ name, profile: targetProfile }) {
                    const suite = `${project.name}-${name}`;
                    return { name, targetProfile, suite, folder: join(scratch, name), gate: yield* BenchGate.open({ ecosystem: 'rust', suite, toolchain, artifact: join(reports, `${name}.json`), ...gating }) };
                }),
            );
            const mergeBase = yield* Effect.cached(
                Effect.all([
                    BenchGate.base({ root, ref: base ?? getBaseRef(nxJsonConfiguration), prepare: NxWorkspace.restore(context) }),
                    run(['cargo', 'metadata', '--format-version', '1', '--no-deps'], { cwd: directory }).pipe(Effect.flatMap(({ stdout }) => BenchmarkError.decode(CargoMetadata, directory)(stdout))),
                ]).pipe(
                    Effect.flatMap(([{ sha, tree }, { build_directory }]) =>
                        fs.realPath(tree).pipe(
                            Effect.map((realTree) => {
                                const basedirs = process.env['SCCACHE_BASEDIRS'];
                                return { sha, cwd: resolve(tree, cwd), env: { CARGO_BUILD_BUILD_DIR: build_directory, ...(basedirs !== undefined && basedirs.length > 0 && { SCCACHE_BASEDIRS: Array.dedupe([basedirs, tree, realTree]).join(delimiter) }) } };
                            }),
                        ),
                    ),
                ),
            );
            yield* fs.remove(reports, { recursive: true, force: true });

            const runSuite = Effect.fnUntraced(function* ({ name, targetProfile, suite, folder, gate }: (typeof suites)[number]) {
                const command = ['cargo', 'bench', '--locked', '--package', pkg, '--bench', name] as const;
                const measured = (benchmarks: Suite['benchmarks'], commit?: string) => BenchmarkError.decode(Suite, folder)({ ecosystem: 'rust', suite, benchmarks, host: { platform, arch, ...(commit !== undefined && { commit }) } });
                const buildBinary = (at: string, env?: Record.ReadonlyRecord<string, string>) =>
                    run([...command, '--no-run', '--message-format=json'], { cwd: at, stderr: 'inherit', ...(env !== undefined && { env }) }).pipe(
                        Effect.flatMap(({ stdout }) =>
                            Effect.fromOption(
                                Array.findFirst(stdout.split('\n'), (line) =>
                                    decodeArtifact(line).pipe(
                                        Option.filter(({ target }) => target.kind.includes('bench')),
                                        Option.map(Struct.get('executable')),
                                    ),
                                ),
                                () => BenchmarkError.of({ _tag: 'Missing', expected: 'Cargo benchmark executable' }, at),
                            ),
                        ),
                    );
                const sides = Effect.fnUntraced(function* () {
                    const held = yield* mergeBase;
                    const [baseBinary, headBinary] = yield* Effect.all([buildBinary(held.cwd, held.env), buildBinary(directory)]);
                    return { sha: held.sha, base: { binary: baseBinary, cwd: held.cwd, label: 'base' }, head: { binary: headBinary, cwd: directory, label: 'head' } };
                });
                yield* fs.makeDirectory(folder, { recursive: true });

                const runCriterion = Effect.fnUntraced(function* () {
                    const { sha, base: prior, head } = yield* sides();
                    const round =
                        ({ binary, cwd: at, label }: typeof head) =>
                        (index: number) => {
                            const home = join(folder, `${label}-${index}`);
                            return run([binary, '--bench', ...__unparsed__], { cwd: at, env: { CRITERION_HOME: home }, stdout: 'inherit', stderr: 'inherit' }).pipe(
                                Effect.andThen(globFiles('**/new/sample.json', home)),
                                Effect.flatMap(
                                    Effect.forEach((file) =>
                                        Effect.all([readJson(CriterionSample, file), readJson(CriterionId, join(dirname(file), 'benchmark.json'))]).pipe(
                                            Effect.flatMap(([{ iters, times }, { full_id }]) => BenchmarkError.decode(Samples, file)(Array.zipWith(times, iters, (t, n) => t / n)).pipe(Effect.map((s) => wallEntry(full_id, s)))),
                                        ),
                                    ),
                                ),
                                Effect.flatMap(measured),
                            );
                        };
                    yield* gate.paired({ baseCommit: sha, base: round(prior), head: round(head) });
                });

                const runInstructions = Effect.fnUntraced(function* () {
                    const held = yield* mergeBase;
                    const measure = Effect.fnUntraced(function* (at: string, label: string, env?: Record.ReadonlyRecord<string, string>, commit?: string) {
                        const home = join(folder, label);
                        const ids = yield* run(['cargo', 'bench', '--locked', '--package', pkg, '--bench', 'timing', '--', '--list'], { cwd: at, stderr: 'inherit', ...(env !== undefined && { env }) }).pipe(
                            Effect.map(({ stdout }) => Array.filterMap(stdout.split(/\r?\n/v), (line) => Result.fromNullishOr(/^(?<id>.+): benchmark$/v.exec(line)?.groups?.['id'], () => undefined))),
                        );
                        yield* run([...command, '--', ...__unparsed__], { cwd: at, stdout: 'inherit', stderr: 'inherit', env: { ...env, GUNGRAUN_HOME: home, GUNGRAUN_SAVE_SUMMARY: 'json' } });
                        const decodeSummary = Effect.fnUntraced(function* (file: string) {
                            const { id, profiles } = yield* readJson(CallgrindSummary, file);
                            const entry = yield* Effect.fromOption(Array.get(ids, globalThis.Number(CALLGRIND_CASE.exec(id)?.groups?.['index'])), () => BenchmarkError.of({ _tag: 'Missing', expected: `timing case at ${id}` }, file));
                            const callgrind = yield* Effect.fromOption(
                                Array.findFirst(profiles, ({ tool }) => tool === 'Callgrind'),
                                () => BenchmarkError.of({ _tag: 'Missing', expected: 'Callgrind profile' }, file),
                            );
                            return { name: entry, metrics: { instructions: { samples: [callgrind.data.total.metrics.Ir.values.new], polarity: 'lower', budget: 'instructions', sampling: 'exact' } } } satisfies Suite['benchmarks'][number];
                        });
                        return yield* measured(yield* Effect.forEach(yield* globFiles('**/summary.json', home), decodeSummary), commit);
                    });
                    yield* gate.compare(yield* measure(held.cwd, 'base', held.env, held.sha), yield* measure(directory, 'head'));
                });

                const native = Effect.fnUntraced(function* (binary: string, at: string, json: string) {
                    yield* run([binary, '--output', json, ...__unparsed__], { cwd: at, stdout: 'inherit', stderr: 'inherit' });
                    return yield* readJson(NativeRows, json);
                });

                const runCounters = Effect.fnUntraced(function* () {
                    const { sha, base: prior, head } = yield* sides();
                    const round = ({ binary, cwd: at, label }: typeof head) =>
                        Effect.fnUntraced(function* (index: number) {
                            const json = join(folder, `${label}-${index}.json`);
                            const decoded = (yield* native(binary, at, json)).map(({ name: entry, digest, threads, ...values }) => ({
                                entry,
                                digest,
                                threads,
                                values,
                                ratio: Option.zipWith(Option.fromUndefinedOr(values.cycles), Option.fromUndefinedOr(values.p_cycles), (c, p) => Array.zipWith(p, c, (perf, all) => perf / all)),
                            }));
                            const low = decoded.filter(({ threads, ratio }) => threads === 'one' && Option.exists(ratio, (ratios) => ratios.some((share) => !Number.between(share, { minimum: P_CORE_FLOOR, maximum: 1 }))));
                            yield* Array.isReadonlyArrayNonEmpty(low) ? Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: `P-core residency below ${P_CORE_FLOOR}; counter measurements are invalid`, findings: Array.map(low, Struct.get('entry')) }, json)) : Effect.void;
                            return yield* measured(
                                decoded.map(({ entry, digest, values, ratio }): Suite['benchmarks'][number] => ({
                                    name: entry,
                                    digest,
                                    metrics: Record.fromEntries([
                                        ...COUNTER_RULES.flatMap(([key, budget, unit]): readonly (readonly [string, Metric])[] => UndefinedOr.match(values[key], { onUndefined: () => [], onDefined: (samples) => [[key, { samples, polarity: 'lower', budget, ...(unit !== undefined && { unit }) }]] })),
                                        ...ratio.pipe(
                                            Option.map((samples): readonly [string, Metric] => ['p_core_ratio', { samples, polarity: 'higher', budget: 'latency' }]),
                                            Option.toArray,
                                        ),
                                    ]),
                                })),
                            );
                        });
                    yield* gate.paired({ baseCommit: sha, base: round(prior), head: round(head) });
                });

                const runSmoke = Effect.fnUntraced(function* () {
                    const rows = yield* native(yield* buildBinary(directory), directory, join(folder, 'smoke.json'));
                    const entries = yield* Effect.forEach(rows, ({ name: entry, digest, wall_ns }) => Effect.mapBoth(Effect.fromNullishOr(wall_ns), { onFailure: () => BenchmarkError.of({ _tag: 'Missing', expected: `wall_ns of ${entry}` }, folder), onSuccess: (samples) => ({ ...wallEntry(entry, samples), digest }) }));
                    yield* gate.smoke(yield* measured(entries));
                });

                yield* Match.value(targetProfile).pipe(Match.when('timing', runCriterion), Match.when('instructions', runInstructions), Match.when('counters', runCounters), Match.when('smoke', runSmoke), Match.exhaustive);
            });
            yield* Effect.validate(suites, runSuite, { discard: true });
        },
    ),
    { Harness },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
