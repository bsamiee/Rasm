import { dirname, join, resolve } from 'node:path';
import process from 'node:process';
import { hashArray } from '@nx/devkit';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { benchmarkExecutor } from '@rasm/benchmark/executor';
import type { Suite } from '@rasm/benchmark/suite';
import { Runtime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Effect, FileSystem, Match, Option, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { UserDirectories } from 'effect/persistence';

// --- [VALUES] --------------------------------------------------------------------------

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
] as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Side = { readonly root: string; readonly at: string; readonly environment: Record.ReadonlyRecord<string, string>; readonly target: string };
type Benchmark = (typeof Suite.Case)['Encoded'];

const Harness = Schema.Literals(['timing', 'counters', 'instructions']);
const NonNeg = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));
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
        NonNeg.pipe(Schema.NonEmptyArray, Schema.optionalKey),
    ),
}).pipe(Schema.NonEmptyArray, Schema.fromJsonString);
const decodeArtifact = Schema.decodeOption(Schema.fromJsonString(Schema.Struct({ reason: Schema.Literal('compiler-artifact'), target: Schema.Struct({ kind: Schema.Tuple([Schema.Literal('bench')]) }), executable: Schema.NonEmptyString })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const missing = (expected: string, subject: string) => () => BenchmarkError.of({ _tag: 'Missing', expected }, subject);
const globFiles = (pattern: string, directory: string) =>
    FileSystem.FileSystem.use((fs) => fs.glob(pattern, { root: directory })).pipe(
        Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, missing(pattern, directory)),
        Effect.map((files) => files.toSorted().map((file) => join(directory, file))),
    );

const compile = ({ at, environment, target }: Side, pkg: string) =>
    runProcess(['cargo', 'bench', '--locked', '--package', pkg, '--bench', target, '--no-run', '--message-format=json'], { cwd: at, stderr: 'inherit', env: environment }).pipe(
        Effect.flatMap(({ stdout }) =>
            Effect.fromOption(
                Array.findFirst(stdout.split('\n'), (line) => decodeArtifact(line)),
                missing('Cargo benchmark executable', at),
            ),
        ),
        Effect.map(Struct.get('executable')),
    );

const installRunner = Effect.fnUntraced(function* ({ at, environment }: Side) {
    const fs = yield* FileSystem.FileSystem;
    const facts = yield* Effect.forEach([['cargo', 'pkgid', '--locked', 'gungraun-runner'] as const, ['rustc', '-vV'] as const, ['rustc', '--print', 'sysroot'] as const], (command) => Effect.map(runProcess(command, { cwd: at, env: environment }), ({ stdout }) => stdout.trim()), { concurrency: 'unbounded' });
    const runner = join(yield* UserDirectories.make().cache('gungraun'), hashArray(facts));
    const binary = join(runner, 'bin', 'gungraun-runner');
    const install = Effect.gen(function* () {
        const staged = yield* fs.makeTempDirectoryScoped({ directory: dirname(runner), prefix: '.install-' });
        yield* runProcess(['cargo', 'install', '--locked', '--root', staged, facts[0]?.replace(/^[^#]*#/v, '') ?? ''], { cwd: at, stderr: 'inherit', env: environment });
        yield* fs.remove(runner, { recursive: true, force: true });
        yield* fs.rename(staged, runner);
    });
    yield* Runtime.hold(`${runner}.lock`).pipe(
        Effect.andThen(
            Effect.when(
                install,
                Effect.map(fs.exists(binary), (held) => !held),
            ),
        ),
        Effect.scoped,
    );
    return binary;
});

const decodeCriterion = (file: string) =>
    Effect.zipWith(NxWorkspace.decodeFile(CriterionSample, file), NxWorkspace.decodeFile(CriterionId, join(dirname(file), 'benchmark.json')), ({ iters, times }, { full_id }): Benchmark => ({ name: full_id, metrics: { wall_ns: { samples: Array.zipWith(times, iters, (time, count) => time / count), unit: 'ns' } } }));

const decodeCallgrind = Effect.fnUntraced(function* (file: string, cases: readonly string[]) {
    const { id, profiles } = yield* NxWorkspace.decodeFile(CallgrindSummary, file);
    const name = yield* Effect.fromOption(Array.get(cases, globalThis.Number(CALLGRIND_CASE.exec(id)?.groups?.['index'])), missing(`timing case at ${id}`, file));
    const { data } = yield* Effect.fromNullishOr(profiles.find(({ tool }) => tool === 'Callgrind')).pipe(Effect.mapError(missing('Callgrind profile', file)));
    return { name, metrics: { instructions: { samples: [data.total.metrics.Ir.values.new], budget: 'instructions', sampling: 'exact' } } } satisfies Benchmark;
});

const counted = ({ name, digest, threads, ...values }: (typeof NativeRows.Type)[number]): Benchmark => {
    const share = Option.zipWith(Option.fromUndefinedOr(values.p_cycles), Option.fromUndefinedOr(values.cycles), (fast, all) => ({ samples: Array.zipWith(fast, all, (part, whole) => part / whole), ...(threads === 'one' && { budget: 'residency' as const }) }));
    return { name, digest, metrics: { ...Record.fromEntries(COUNTER_RULES.flatMap(([metric, budget, unit]) => Array.fromNullishOr(values[metric]).map((samples) => [metric, { samples, budget, ...(unit !== undefined && { unit }) }] as const))), ...Record.getSomes({ p_core_ratio: share }) } };
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const bench = Object.assign(
    benchmarkExecutor(
        {
            description: 'Runs Criterion, counter, and Callgrind benchmarks in each of the merge-base and head trees and compares the two sides with @rasm/benchmark statistics',
            options: {
                cwd: Schema.NonEmptyString.annotate({ description: 'Cargo workspace root relative to the Nx workspace root' }),
                package: Schema.NonEmptyString.annotate({ description: 'Selected Cargo package' }),
                targets: Schema.NonEmptyArray(Schema.Struct({ name: Schema.NonEmptyString.check(Schema.isPattern(/^(?!\.{1,2}$)[^\/\\]+$/v)), profile: Harness })).annotate({ description: 'Benchmark targets with the harness profile each one runs' }),
                profile: Schema.optionalKey(Harness).annotate({ description: 'Harness profile run alone; absent runs paired timing and the counter profile of the host platform' }),
            },
            thresholds: { alpha: 0.01, instructionMinDeltaRatio: 0.01, noiseFloorNs: 1, allocTolerance: 0 },
        },
        function* ({ cwd, package: pkg, targets, profile, __unparsed__: words }, { root, project }) {
            const directory = resolve(root, cwd);
            const modes: readonly (typeof Harness.Type)[] = UndefinedOr.match(profile, { onUndefined: () => ['timing', ...Array.fromNullishOr(INSTRUCTION_PROFILES[process.platform])], onDefined: Array.of });
            const suiteOf = (target: { readonly name: string }) => `${project.name}-${target.name}`;
            const [toolchain, { build_directory }] = yield* Effect.all(
                [Effect.map(runProcess(['rustc', '--version'], { cwd: directory }), ({ stdout }) => stdout.trim()), runProcess(['cargo', 'metadata', '--format-version', '1', '--no-deps'], { cwd: directory }).pipe(Effect.flatMap(({ stdout }) => NxWorkspace.decode(CargoMetadata, directory)(stdout)))],
                { concurrency: 'unbounded' },
            );
            const suites = yield* Effect.succeed(targets.filter((target) => modes.includes(target.profile)).map(suiteOf)).pipe(Effect.filterOrFail(Array.isArrayNonEmpty, missing(`${modes.join(', ')} benchmark targets`, project.name)));
            const prepare = Effect.fnUntraced(function* ({ root: tree, environment }: { readonly root: string; readonly environment: Record.ReadonlyRecord<string, string> }, suite: string) {
                const { name, profile: harness } = yield* Effect.fromNullishOr(targets.find((target) => suiteOf(target) === suite));
                const side = { root: tree, at: resolve(tree, cwd), environment: { ...environment, ...(tree !== root && { CARGO_BUILD_BUILD_DIR: build_directory }) }, target: name };
                return yield* harness === 'instructions'
                    ? Effect.gen(function* () {
                          const listing = yield* Effect.fromNullishOr(targets.find((target) => target.profile === 'timing')).pipe(Effect.mapError(missing('timing benchmark target listing the cases', project.name)));
                          const binary = yield* compile({ ...side, target: listing.name }, pkg);
                          const { stdout } = yield* runProcess([binary, '--bench', '--list'], { cwd: side.at, stderr: 'inherit', env: side.environment });
                          const cases = Array.filterMap(stdout.split(/\r?\n/v), (line) => Result.fromNullishOr(/^(?<id>.+): benchmark$/v.exec(line)?.groups?.['id'], () => undefined));
                          return { ...side, harness, cases, runner: yield* installRunner(side) };
                      })
                    : Effect.map(compile(side, pkg), (binary) => ({ ...side, harness, binary }));
            });
            return {
                ecosystem: 'rust',
                suites,
                host: { toolchain },
                prepare,
                measure: (side: Effect.Success<ReturnType<typeof prepare>>, { folder }) => {
                    const { environment, target } = side;
                    const inherited = { cwd: side.at, stdout: 'inherit', stderr: 'inherit' } as const;
                    return Match.value(side).pipe(
                        Match.when({ harness: 'timing' }, ({ binary }) => runProcess([binary, '--bench', ...words], { ...inherited, env: { ...environment, CRITERION_HOME: folder } }).pipe(Effect.andThen(globFiles('**/new/sample.json', folder)), Effect.flatMap(Effect.forEach(decodeCriterion)))),
                        Match.when({ harness: 'counters' }, ({ binary }) => runProcess([binary, '--output', join(folder, 'counters.json'), ...words], { ...inherited, env: environment }).pipe(Effect.andThen(NxWorkspace.decodeFile(NativeRows, join(folder, 'counters.json'))), Effect.map(Array.map(counted)))),
                        Match.when({ harness: 'instructions' }, ({ cases, runner }) =>
                            runProcess(['cargo', 'bench', '--locked', '--package', pkg, '--bench', target, '--', ...words], { ...inherited, env: { ...environment, GUNGRAUN_RUNNER: runner, GUNGRAUN_HOME: folder, GUNGRAUN_SAVE_SUMMARY: 'json' } }).pipe(
                                Effect.andThen(globFiles('**/summary.json', folder)),
                                Effect.flatMap(Effect.forEach((file) => decodeCallgrind(file, cases))),
                            ),
                        ),
                        Match.exhaustive,
                        Effect.map((benchmarks) => ({ benchmarks })),
                    );
                },
            };
        },
    ),
    { Harness },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { bench };
