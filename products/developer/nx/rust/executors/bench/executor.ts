import { homedir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import process from 'node:process';
import { hashArray } from '@nx/devkit';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { BenchGate } from '@rasm/benchmark/gate';
import { Suite } from '@rasm/benchmark/suite';
import { checkouts } from '@rasm/nx/checkouts';
import { executor } from '@rasm/nx/executor';
import { Runtime } from '@rasm/nx/runtime';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Match, Number, Option, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const P_CORE_FLOOR = 0.98;
const INSTRUCTION_PROFILES: Record.ReadonlyRecord<string, 'counters' | 'instructions'> = { darwin: 'counters', linux: 'instructions' };
const CALLGRIND_CASE = /^case_(?<index>\d+)$/v;

const COUNTER_RULES = [
    ['instructions', 'instructions'],
    ['cycles', 'latency'],
    ['p_instructions', 'latency'],
    ['p_cycles', 'latency'],
    ['energy_nj', 'latency', 'nJ'],
    ['cache_misses', 'latency'],
    ['branch_misses', 'latency'],
] as const satisfies readonly (readonly [string, Metric['budget'], string?])[];

// --- [TYPES] ---------------------------------------------------------------------------

type Metric = Suite['benchmarks'][number]['metrics'][string];

const Harness = Schema.Literals(['timing', 'counters', 'instructions']);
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

const NativeRows = Schema.Struct({
    name: Schema.NonEmptyString,
    digest: Schema.NonEmptyString,
    threads: Schema.Literals(['one', 'pool']),
    ...Struct.Record(
        COUNTER_RULES.map(([key]) => key),
        Schema.optionalKey(Samples),
    ),
}).pipe(Schema.NonEmptyArray, Schema.fromJsonString);
const decodeArtifact = Schema.decodeOption(Schema.fromJsonString(Schema.Struct({ reason: Schema.Literal('compiler-artifact'), target: Schema.Struct({ kind: Schema.Array(Schema.String) }), executable: Schema.NonEmptyString })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const readJson = <S extends Schema.Top & { readonly DecodingServices: never }>(schema: S, file: string) => FileSystem.FileSystem.use((fs) => fs.readFileString(file)).pipe(Effect.flatMap(BenchmarkError.decode(schema, file)));
const globFiles = (pattern: string, directory: string) =>
    FileSystem.FileSystem.use((fs) => fs.glob(pattern, { root: directory })).pipe(
        Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => BenchmarkError.of({ _tag: 'Missing', expected: pattern }, directory)),
        Effect.map((files) => files.toSorted().map((file) => join(directory, file))),
    );

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const bench = Object.assign(
    executor(
        Schema.Struct({
            cwd: Schema.NonEmptyString.annotate({ description: 'Cargo workspace root relative to the Nx workspace root' }),
            package: Schema.NonEmptyString.annotate({ description: 'Selected Cargo package' }),
            targets: Schema.NonEmptyArray(Schema.Struct({ name: Schema.NonEmptyString.check(Schema.isPattern(/^(?!\.{1,2}$)[^\/\\]+$/v)), profile: Harness })).annotate({ description: 'Benchmark targets with the harness profile each one runs' }),
            outputDir: Schema.NonEmptyString.annotate({ description: 'Directory relative to the workspace root where each suite report is written' }),
            profile: Schema.optionalKey(Harness).annotate({ description: 'Harness profile run alone; absent runs paired timing and the counter profile of the host platform' }),
            ...checkouts.options,
            ...BenchGate.options({ alpha: 0.01, minDeltaRatio: 0.05, instructionMinDeltaRatio: 0.01, noiseFloorNs: 1, tailRatio: 0.1 }),
        }).annotate({ description: 'Runs Criterion, counter, and Callgrind benchmarks in each of the merge-base and head trees and compares the two sides with @rasm/benchmark statistics' }),
        function* ({ cwd, package: pkg, targets, outputDir, profile, base, __unparsed__, ...gating }, context) {
            const { root, project } = context;
            const directory = resolve(root, cwd);
            const fs = yield* FileSystem.FileSystem;
            const reports = resolve(root, outputDir);
            const modes: readonly (typeof Harness.Type)[] = UndefinedOr.match(profile, { onUndefined: () => ['timing', ...Array.fromNullishOr(INSTRUCTION_PROFILES[process.platform])], onDefined: Array.of });
            const selected = targets.filter((target) => modes.includes(target.profile));
            yield* Array.isReadonlyArrayNonEmpty(selected) ? Effect.void : Effect.fail(BenchmarkError.of({ _tag: 'Missing', expected: `${modes.join(', ')} benchmark targets` }, project.name));
            const [toolchain, scratch, { build_directory }, { base: prior, head }] = yield* Effect.all(
                [
                    Effect.map(run(['rustc', '--version'], { cwd: directory }), ({ stdout }) => stdout.trim()),
                    fs.makeTempDirectoryScoped({ prefix: 'bench-rust-' }),
                    run(['cargo', 'metadata', '--format-version', '1', '--no-deps'], { cwd: directory }).pipe(Effect.flatMap(({ stdout }) => BenchmarkError.decode(CargoMetadata, directory)(stdout))),
                    checkouts(context, { base }),
                ],
                { concurrency: 'unbounded' },
            );
            const suites = yield* Effect.forEach(
                selected,
                Effect.fnUntraced(function* ({ name, profile: targetProfile }) {
                    const suite = `${project.name}-${name}`;
                    return { name, targetProfile, suite, folder: join(scratch, name), gate: yield* BenchGate.open({ ecosystem: 'rust', suite, toolchain, artifact: join(reports, `${name}.json`), ...gating }) };
                }),
            );
            const sides = { base: { ...prior, environment: { ...prior.environment, CARGO_BUILD_BUILD_DIR: build_directory } }, head };
            const buildTarget = <S extends (typeof sides)['head']>(side: S, targetName: string) =>
                run(['cargo', 'bench', '--locked', '--package', pkg, '--bench', targetName, '--no-run', '--message-format=json'], { cwd: resolve(side.root, cwd), stderr: 'inherit', env: side.environment }).pipe(
                    Effect.flatMap(({ stdout }) =>
                        Effect.fromOption(
                            Array.findFirst(stdout.split('\n'), (line) =>
                                decodeArtifact(line).pipe(
                                    Option.filter(({ target }) => target.kind.includes('bench')),
                                    Option.map(Struct.get('executable')),
                                ),
                            ),
                            () => BenchmarkError.of({ _tag: 'Missing', expected: 'Cargo benchmark executable' }, side.root),
                        ),
                    ),
                    Effect.map((binary) => ({ ...side, binary })),
                );
            const compiled = yield* Effect.all(Record.fromIterableWith(targets, ({ name }) => [name, Effect.all({ base: Effect.cached(buildTarget(sides.base, name)), head: Effect.cached(buildTarget(sides.head, name)) })]));
            const binariesFor = (targetName: string) =>
                Effect.fromNullishOr(compiled[targetName]).pipe(
                    Effect.mapError(() => BenchmarkError.of({ _tag: 'Missing', expected: `${targetName} benchmark target` }, project.name)),
                    Effect.flatMap(({ base: baseBinary, head: headBinary }) => Effect.all({ base: baseBinary, head: headBinary })),
                );
            yield* fs.remove(reports, { recursive: true, force: true });

            const runSuite = Effect.fnUntraced(function* ({ name, targetProfile, suite, folder, gate }: (typeof suites)[number]) {
                const command = ['cargo', 'bench', '--locked', '--package', pkg, '--bench', name] as const;
                const measured = (benchmarks: Suite['benchmarks']) => BenchmarkError.decode(Suite, folder)({ ecosystem: 'rust', suite, benchmarks, host: { platform: process.platform, arch: process.arch } });
                yield* fs.makeDirectory(folder, { recursive: true });

                const runCriterion = Effect.fnUntraced(function* () {
                    yield* gate.paired({
                        ...(yield* binariesFor(name)),
                        measure: ({ root: at, environment, binary }, label) => {
                            const home = join(folder, label);
                            return run([binary, '--bench', ...__unparsed__], { cwd: resolve(at, cwd), env: { ...environment, CRITERION_HOME: home }, stdout: 'inherit', stderr: 'inherit' }).pipe(
                                Effect.andThen(globFiles('**/new/sample.json', home)),
                                Effect.flatMap(
                                    Effect.forEach((file) =>
                                        Effect.all([readJson(CriterionSample, file), readJson(CriterionId, join(dirname(file), 'benchmark.json'))]).pipe(
                                            Effect.flatMap(([{ iters, times }, { full_id }]) =>
                                                BenchmarkError.decode(Samples, file)(Array.zipWith(times, iters, (t, n) => t / n)).pipe(Effect.map((samples): Suite['benchmarks'][number] => ({ name: full_id, metrics: { wall_ns: { samples, unit: 'ns', polarity: 'lower', budget: 'latency' } } }))),
                                            ),
                                        ),
                                    ),
                                ),
                                Effect.flatMap(measured),
                            );
                        },
                    });
                });

                const runInstructions = Effect.fnUntraced(function* () {
                    const { name: timing } = yield* Effect.fromOption(
                        Array.findFirst(targets, (target) => target.profile === 'timing'),
                        () => BenchmarkError.of({ _tag: 'Missing', expected: 'timing benchmark target listing the cases' }, project.name),
                    );
                    const { base: baseTiming, head: headTiming } = yield* binariesFor(timing);
                    const cacheRoot = Option.getOrElse(Option.liftPredicate(process.env['XDG_CACHE_HOME'] ?? '', String.isNonEmpty), () => join(homedir(), '.cache'));
                    const prepare = Effect.fnUntraced(function* <S extends (typeof sides)['head'] & { readonly binary: string }>(side: S) {
                        const at = resolve(side.root, cwd);
                        const [{ stdout }, { stdout: compiler }, { stdout: sysroot }, { stdout: listed }] = yield* Effect.all(
                            [
                                run(['cargo', 'pkgid', '--locked', 'gungraun-runner'], { cwd: at, env: side.environment }),
                                run(['rustc', '-vV'], { cwd: at, env: side.environment }),
                                run(['rustc', '--print', 'sysroot'], { cwd: at, env: side.environment }),
                                run([side.binary, '--bench', '--list'], { cwd: at, stderr: 'inherit', env: side.environment }),
                            ],
                            { concurrency: 'unbounded' },
                        );
                        const pkgid = stdout.trim();
                        const runner = join(cacheRoot, 'gungraun', hashArray([pkgid, compiler.trim(), sysroot.trim()]));
                        const runnerBin = join(runner, 'bin', process.platform === 'win32' ? 'gungraun-runner.exe' : 'gungraun-runner');
                        yield* Effect.scoped(
                            Effect.gen(function* () {
                                yield* Runtime.hold(`${runner}.lock`);
                                const installed = yield* fs.exists(runnerBin);
                                yield* installed
                                    ? Effect.void
                                    : Effect.gen(function* () {
                                          yield* fs.makeDirectory(dirname(runner), { recursive: true });
                                          const staged = yield* fs.makeTempDirectoryScoped({ directory: dirname(runner), prefix: '.install-' });
                                          yield* run(['cargo', 'install', '--locked', '--root', staged, pkgid.replace(/^[^#]*#/v, '')], { cwd: at, stderr: 'inherit', env: side.environment });
                                          yield* fs.remove(runner, { recursive: true, force: true });
                                          yield* fs.rename(staged, runner);
                                      });
                            }),
                        );
                        const ids = Array.filterMap(listed.split(/\r?\n/v), (line) => Result.fromNullishOr(/^(?<id>.+): benchmark$/v.exec(line)?.groups?.['id'], () => undefined));
                        return { ...side, runnerBin, ids };
                    });
                    const prepared = yield* Effect.all({ base: prepare(baseTiming), head: prepare(headTiming) });
                    const measure = Effect.fnUntraced(function* ({ root: tree, environment, runnerBin, ids }: (typeof prepared)['head'], label: string) {
                        const at = resolve(tree, cwd);
                        const home = join(folder, label);
                        yield* run([...command, '--', ...__unparsed__], { cwd: at, stdout: 'inherit', stderr: 'inherit', env: { ...environment, GUNGRAUN_RUNNER: runnerBin, GUNGRAUN_HOME: home, GUNGRAUN_SAVE_SUMMARY: 'json' } });
                        const decodeSummary = Effect.fnUntraced(function* (file: string) {
                            const { id, profiles } = yield* readJson(CallgrindSummary, file);
                            const entry = yield* Effect.fromOption(Array.get(ids, globalThis.Number(CALLGRIND_CASE.exec(id)?.groups?.['index'])), () => BenchmarkError.of({ _tag: 'Missing', expected: `timing case at ${id}` }, file));
                            const callgrind = yield* Effect.fromOption(
                                Array.findFirst(profiles, ({ tool }) => tool === 'Callgrind'),
                                () => BenchmarkError.of({ _tag: 'Missing', expected: 'Callgrind profile' }, file),
                            );
                            return { name: entry, metrics: { instructions: { samples: [callgrind.data.total.metrics.Ir.values.new], polarity: 'lower', budget: 'instructions', sampling: 'exact' } } } satisfies Suite['benchmarks'][number];
                        });
                        return yield* measured(yield* Effect.forEach(yield* globFiles('**/summary.json', home), decodeSummary));
                    });
                    yield* gate.paired({ ...prepared, measure });
                });

                const runCounters = Effect.fnUntraced(function* () {
                    yield* gate.paired({
                        ...(yield* binariesFor(name)),
                        measure: Effect.fnUntraced(function* ({ root: at, environment, binary }, label) {
                            const json = join(folder, `${label}.json`);
                            yield* run([binary, '--output', json, ...__unparsed__], { cwd: resolve(at, cwd), env: environment, stdout: 'inherit', stderr: 'inherit' });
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
                        }),
                    });
                });

                yield* Match.value(targetProfile).pipe(Match.when('timing', runCriterion), Match.when('instructions', runInstructions), Match.when('counters', runCounters), Match.exhaustive);
            });
            yield* Effect.validate(suites, runSuite, { discard: true });
        },
    ),
    { Harness },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
