import { dirname, join, resolve } from 'node:path';
import process from 'node:process';
import { hashArray } from '@nx/devkit';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { benchmarkExecutor } from '@rasm/benchmark/executor';
import type { Suite } from '@rasm/benchmark/suite';
import { NxRuntime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Effect, FileSystem, Option, Record, Result, Schema, Struct } from 'effect';
import { UserDirectories } from 'effect/persistence';

// --- [VALUES] --------------------------------------------------------------------------

const CALLGRIND_CASE = /^case_(?<index>\d+)$/v;
const COUNTERS = { instructions: { budget: 'instructions' }, cycles: {}, p_instructions: {}, p_cycles: {}, energy_nj: { unit: 'nJ' }, cache_misses: {}, branch_misses: {} } as const;
const COUNTING_HARNESS: Record.ReadonlyRecord<string, 'counters' | 'instructions'> = { darwin: 'counters', linux: 'instructions' };

// --- [TYPES] ---------------------------------------------------------------------------

type Benchmark = (typeof Suite.Case)['Encoded'];
type Side = { readonly cwd: string; readonly environment: Record.ReadonlyRecord<string, string>; readonly pkg: string; readonly target: string; readonly listing: string | undefined; readonly words: readonly string[] };

const NonNegative = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));

const CallgrindSummary = Schema.fromJsonString(
    Schema.Struct({ id: Schema.String.check(Schema.isPattern(CALLGRIND_CASE)), profiles: Schema.Array(Schema.Struct({ tool: Schema.String, data: Schema.Struct({ total: Schema.Struct({ metrics: Schema.Struct({ Ir: Schema.Struct({ values: Schema.Struct({ new: Schema.Finite }) }) }) }) }) })) }),
);

const CargoMetadata = Schema.fromJsonString(Schema.Struct({ build_directory: Schema.NonEmptyString }));
const CounterRows = Schema.Struct({ name: Schema.NonEmptyString, digest: Schema.NonEmptyString, threads: Schema.Literals(['one', 'pool']), ...Record.map(COUNTERS, () => NonNegative.pipe(Schema.NonEmptyArray, Schema.optionalKey)) }).pipe(Schema.NonEmptyArray, Schema.fromJsonString);
const CriterionId = Schema.fromJsonString(Schema.Struct({ full_id: Schema.NonEmptyString }));

const CriterionSample = Schema.fromJsonString(
    Schema.Struct({ iters: Schema.NonEmptyArray(Schema.Int.check(Schema.isGreaterThan(0))), times: Schema.NonEmptyArray(Schema.Finite.check(Schema.isGreaterThan(0))) }).check(Schema.makeFilter(({ iters, times }) => iters.length === times.length || 'Criterion iteration and measurement counts differ')),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const missing = (expected: string, subject: string) => () => BenchmarkError.of({ _tag: 'Missing', expected }, subject);

// --- [DECODING]

const decodeArtifact = Schema.decodeOption(Schema.fromJsonString(Schema.Struct({ reason: Schema.Literal('compiler-artifact'), target: Schema.Struct({ kind: Schema.Tuple([Schema.Literal('bench')]) }), executable: Schema.NonEmptyString })));

const decodeCallgrind = Effect.fnUntraced(function* (file: string, cases: readonly string[]) {
    const { id, profiles } = yield* NxWorkspace.decodeFile(CallgrindSummary, file);
    const name = yield* Effect.fromOption(Array.get(cases, globalThis.Number(CALLGRIND_CASE.exec(id)?.groups?.['index'])), missing(`timing case at ${id}`, file));
    const { data } = yield* Effect.fromNullishOr(profiles.find(({ tool }) => tool === 'Callgrind')).pipe(Effect.mapError(missing('Callgrind profile', file)));
    return { name, metrics: { instructions: { samples: [data.total.metrics.Ir.values.new], budget: 'instructions', sampling: 'exact' } } } satisfies Benchmark;
});

const decodeCriterion = (file: string) =>
    Effect.zipWith(NxWorkspace.decodeFile(CriterionSample, file), NxWorkspace.decodeFile(CriterionId, join(dirname(file), 'benchmark.json')), ({ iters, times }, { full_id }): Benchmark => ({ name: full_id, metrics: { wall_ns: { samples: Array.zipWith(times, iters, (time, count) => time / count), unit: 'ns' } } }));

const toBenchmark = ({ name, digest, threads, ...values }: (typeof CounterRows.Type)[number]): Benchmark => {
    const series = Record.map(COUNTERS, (traits, metric) => Option.map(Option.fromUndefinedOr(values[metric]), (samples) => ({ samples, ...traits })));
    const share = Option.zipWith(series.p_cycles, series.cycles, (fast, all) => ({ samples: Array.zipWith(fast.samples, all.samples, (part, whole) => part / whole), ...(threads === 'one' && { budget: 'residency' as const }) }));
    return { name, digest, metrics: Record.getSomes({ ...series, p_core_ratio: share }) };
};

// --- [EXECUTION]

const compile = ({ cwd, environment, pkg }: Side, target: string) =>
    runProcess(['cargo', 'bench', '--locked', '--package', pkg, '--bench', target, '--no-run', '--message-format=json'], { cwd, stderr: 'inherit', env: environment }).pipe(
        Effect.flatMap(({ lines }) =>
            Effect.fromOption(
                Array.findFirst(lines, (line) => decodeArtifact(line)),
                missing('Cargo benchmark executable', cwd),
            ),
        ),
        Effect.map(Struct.get('executable')),
    );

const globFiles = (pattern: string, directory: string) =>
    FileSystem.FileSystem.use((fs) => fs.glob(pattern, { root: directory })).pipe(
        Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, missing(pattern, directory)),
        Effect.map((files) => files.toSorted().map((file) => join(directory, file))),
    );

const installRunner = Effect.fnUntraced(function* ({ cwd, environment }: Side) {
    const fs = yield* FileSystem.FileSystem;
    const facts = yield* Effect.forEach([['cargo', 'pkgid', '--locked', 'gungraun-runner'] as const, ['rustc', '-vV'] as const, ['rustc', '--print', 'sysroot'] as const], (command) => Effect.map(runProcess(command, { cwd, env: environment }), ({ text }) => text), { concurrency: 'unbounded' });
    const runner = join(yield* UserDirectories.make().cache('gungraun'), hashArray(facts));
    const binary = join(runner, 'bin', 'gungraun-runner');
    const install = Effect.gen(function* () {
        const staged = yield* fs.makeTempDirectoryScoped({ directory: dirname(runner), prefix: '.install-' });
        yield* runProcess(['cargo', 'install', '--locked', '--root', staged, facts[0]?.replace(/^[^#]*#/v, '') ?? ''], { cwd, stderr: 'inherit', env: environment });
        yield* fs.remove(runner, { recursive: true, force: true });
        yield* fs.rename(staged, runner);
    });
    yield* NxRuntime.lock(`${runner}.lock`).pipe(
        Effect.andThen(
            Effect.when(
                install,
                Effect.map(fs.exists(binary), (exists) => !exists),
            ),
        ),
        Effect.scoped,
    );
    return binary;
});

const runHarness = ({ cwd, environment }: Side, command: readonly [string, ...string[]], added: Record.ReadonlyRecord<string, string> = {}) => runProcess(command, { cwd, stdout: 'inherit', stderr: 'inherit', env: { ...environment, ...added } });

const HARNESSES = {
    timing: Effect.fnUntraced(function* (side: Side) {
        const binary = yield* compile(side, side.target);
        return (folder: string) => runHarness(side, [binary, '--bench', ...side.words], { CRITERION_HOME: folder }).pipe(Effect.andThen(globFiles('**/new/sample.json', folder)), Effect.flatMap(Effect.forEach(decodeCriterion)));
    }),
    counters: Effect.fnUntraced(function* (side: Side) {
        const binary = yield* compile(side, side.target);
        return (folder: string) => runHarness(side, [binary, '--output', join(folder, 'counters.json'), ...side.words]).pipe(Effect.andThen(NxWorkspace.decodeFile(CounterRows, 'counters.json', { root: folder })), Effect.map(Array.map(toBenchmark)));
    }),
    instructions: Effect.fnUntraced(function* (side: Side) {
        const { cwd, environment, pkg, target, words } = side;
        const timing = yield* Effect.mapError(Effect.fromNullishOr(side.listing), missing('timing benchmark target listing the cases', pkg));
        const binary = yield* compile(side, timing);
        const { lines } = yield* runProcess([binary, '--bench', '--list'], { cwd, stderr: 'inherit', env: environment });
        const cases = Array.filterMap(lines, (line) => Result.fromNullishOr(/^(?<id>.+): benchmark$/v.exec(line)?.groups?.['id'], () => undefined));
        const runner = yield* installRunner(side);
        return (folder: string) =>
            runHarness(side, ['cargo', 'bench', '--locked', '--package', pkg, '--bench', target, '--', ...words], { GUNGRAUN_RUNNER: runner, GUNGRAUN_HOME: folder, GUNGRAUN_SAVE_SUMMARY: 'json' }).pipe(
                Effect.andThen(globFiles('**/summary.json', folder)),
                Effect.flatMap(Effect.forEach((file) => decodeCallgrind(file, cases))),
            );
    }),
};

const Profile = Schema.Literals(Struct.keys(HARNESSES));

// --- [COMPOSITION] ---------------------------------------------------------------------

const benchExecutor = Object.assign(
    benchmarkExecutor(
        {
            description: 'Runs Criterion, counter, and Callgrind benchmarks in each of the merge-base and head trees and compares the two sides with @rasm/benchmark statistics',
            options: {
                cwd: Schema.NonEmptyString.annotate({ description: 'Cargo workspace root relative to the Nx workspace root' }),
                package: Schema.NonEmptyString.annotate({ description: 'Selected Cargo package' }),
                targets: Schema.NonEmptyArray(Schema.Struct({ name: Schema.NonEmptyString.check(Schema.isPattern(/^(?!\.{1,2}$)[^\/\\]+$/v)), profile: Profile })).annotate({ description: 'Benchmark targets with the harness profile each one runs' }),
                profile: Schema.optionalKey(Profile).annotate({ description: 'Harness profile run alone; absent runs paired timing and the counter profile of the host platform' }),
            },
            thresholds: { alpha: 0.01, instructionMinDeltaRatio: 0.01, noiseFloorNs: 1, allocTolerance: 0 },
        },
        Effect.fnUntraced(function* ({ cwd, package: pkg, targets, profile, __unparsed__: words }, { root, project }) {
            const directory = resolve(root, cwd);
            const profiles = profile === undefined ? ['timing', ...Array.fromNullishOr(COUNTING_HARNESS[process.platform])] : [profile];
            const selected: Record.ReadonlyRecord<string, (typeof targets)[number]> = Record.fromIterableWith(
                targets.filter((target) => profiles.includes(target.profile)),
                (target) => [`${project.name}-${target.name}`, target],
            );
            const suites = yield* Effect.succeed(Record.keys(selected)).pipe(Effect.filterOrFail(Array.isArrayNonEmpty, missing(`${profiles.join(', ')} benchmark targets`, project.name)));
            const [toolchain, { build_directory }] = yield* Effect.all(
                [Effect.map(runProcess(['rustc', '--version'], { cwd: directory }), Struct.get('text')), runProcess(['cargo', 'metadata', '--format-version', '1', '--no-deps'], { cwd: directory }).pipe(Effect.flatMap(({ stdout }) => NxWorkspace.decode(CargoMetadata, directory)(stdout)))],
                { concurrency: 'unbounded' },
            );
            const listing = targets.find((target) => target.profile === 'timing')?.name;
            const prepare = Effect.fnUntraced(function* ({ root: tree, environment }: { readonly root: string; readonly environment: Record.ReadonlyRecord<string, string> }, suite: string) {
                const { name, profile: harness } = yield* Effect.fromNullishOr(selected[suite]);
                const measure = yield* HARNESSES[harness]({ cwd: resolve(tree, cwd), environment: { ...environment, ...(tree !== root && { CARGO_BUILD_BUILD_DIR: build_directory }) }, pkg, target: name, listing, words });
                return ({ folder }: { readonly folder: string }) => Effect.map(measure(folder), (benchmarks) => ({ benchmarks }));
            });
            return { ecosystem: 'rust', suites, host: { toolchain }, prepare };
        }),
    ),
    { Profile },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { benchExecutor };
