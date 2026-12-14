import { availableParallelism } from 'node:os';
import { basename, join, resolve } from 'node:path';
import { env } from 'node:process';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Policy } from '@rasm/nx/benchmark/policy';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Console, Effect, FileSystem, Number, Option, Record, Schema, String, Struct } from 'effect';
import { CMakeTree } from '#/cmake-tree';
import { Comparison } from '#/executors/bench/comparison';
import { Report } from '#/executors/bench/report';

// --- [CONSTANTS] -----------------------------------------------------------------------

const GPU_DIAGNOSTICS = ['MTL_DEBUG_LAYER', 'MTL_SHADER_VALIDATION', 'MTL_CAPTURE_ENABLED', 'MTL_HUD_ENABLED'] as const;

const ONCE = ['--benchmark_dry_run=false', '--benchmark_repetitions=1'] as const;
const DRY = ['--benchmark_dry_run=true'] as const;
const INSTRUCTION_FLAGS = [...ONCE, '--benchmark_min_time=0.05s', '--benchmark_min_warmup_time=0.01'] as const;
const LEDGER_FLAGS = [...ONCE, '--benchmark_min_time=16x', '--benchmark_min_warmup_time=0.001'] as const;

const POSIX_OPERATORS = /[$()*+.?[\\^{|]/gu;
const SCREENED_PAIRS = { stored: 1, paired: 3 } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const runBench = executor(
    Schema.Struct({
        tree: Schema.String.annotate({ description: 'Folder of the presets file, relative to the workspace root' }),
        presets: Schema.NonEmptyArray(CMakeTree.PresetStep).annotate({ description: 'Configure presets (and optional cmake --build arguments) run before benchmarking' }),
        executables: Schema.NonEmptyArray(Schema.String).annotate({ description: 'Built benchmark executable paths relative to the workspace root' }),
        outputDir: Schema.String.annotate({ description: 'Directory relative to the workspace root where benchmark JSON outputs are written' }),
        paired: executor.defaulted(Schema.Boolean, false, 'Compares timing of alternating fresh processes from the merge base and the current workspace'),
        baseRef: executor.defaulted(Schema.NonEmptyString, 'origin/main', 'Ref whose merge base with HEAD a paired run measures as its base'),
        minTime: executor.defaulted(Schema.Finite.check(Schema.isGreaterThan(0)), 0.1, 'Seconds each case runs in one timed process'),
        minWarmupTime: executor.defaulted(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 0.05, 'Seconds each case warms up in one timed process'),
        ...BenchGate.options({ alpha: 0.05, minDeltaRatio: 0.05, instructionMinDeltaRatio: 0.01, noiseFloorNs: 0, allocTolerance: 0.01, allocToleranceBytes: 64 }),
        smoke: executor.defaulted(Schema.Boolean, false, 'Runs Google Benchmark dry-run verification without baseline gating or updates'),
    }).annotate({
        description: 'Builds Release Google Benchmark executables, gates their counts against a committed baseline or the parent commit, and compares timing as paired builds',
    }),
    function* ({ tree, presets, executables, outputDir, paired, baseRef, minTime, minWarmupTime, smoke, __unparsed__: words, ...gating }, { root, project }) {
        yield* Array.match(
            GPU_DIAGNOSTICS.filter((name) => !smoke && !['', '0', undefined].includes(env[name])),
            {
                onEmpty: () => Effect.void,
                onNonEmpty: (findings) => Effect.fail(NxError.of({ _tag: 'Refused', detail: 'a measured run refuses Metal validation, capture, and HUD variables', findings }, project.name)),
            },
        );
        const fs = yield* FileSystem.FileSystem;
        const policy = new Policy(Struct.pick(gating, Struct.keys(Policy.thresholds)));
        const outFolder = join(root, outputDir);
        const build = (workspaceRoot: string) => {
            const source = new CMakeTree({ workspaceRoot, tree });
            return Effect.forEach(
                presets,
                ({ configure, build: held }) =>
                    source.exclusive(
                        Effect.flatMap(source.configure(project.data.root, configure, []), (configured) => Effect.forEach(Array.fromNullishOr(held), (argv) => configured.build(argv, []), { discard: true })),
                        configure,
                    ),
                { discard: true },
            );
        };
        yield* build(root);
        yield* fs.makeDirectory(outFolder, { recursive: true });
        const parent = yield* Effect.cached(
            Effect.gen(function* () {
                const { stdout } = yield* run(['git', 'status', '--porcelain', '--untracked-files=normal'], { cwd: root });
                const held = String.isEmpty(stdout) ? 'HEAD^' : 'HEAD';
                const { sha, tree: at } = yield* BenchGate.base({ root, ref: paired ? baseRef : held });
                yield* Effect.when(build(at), fs.exists(join(at, project.data.root)));
                return { sha, at };
            }),
        );
        const mode = paired ? 'paired' : 'stored';
        yield* Effect.forEach(
            executables,
            Effect.fnUntraced(function* (executable) {
                const suite = basename(executable).replace(/\.exe$/iu, '');
                const partial = words.length > 0 && !gating.updateBaseline;
                const shared = { root, ecosystem: 'cpp', suite, ...Struct.omit(gating, ['baselinesDir']) };
                const artifact = join(outFolder, `${suite}.suite.json`);
                const gate = yield* BenchGate.open({ ...shared, artifact, baselinesDir: gating.baselinesDir, ...(smoke || paired || partial ? { diagnostic: true } : { words }) });
                const invoke = Effect.fnUntraced(function* (at: string, label: string, flags: readonly string[], counting: Record.ReadonlyRecord<string, string>, classes?: Report['classes']) {
                    const outFile = join(outFolder, `${suite}.${label}.json`);
                    yield* fs.remove(outFile, { force: true });
                    yield* run([join(at, executable), ...words, ...flags, `--benchmark_out=${outFile}`, '--benchmark_out_format=json'], { cwd: at, env: counting, extendEnv: true, ...(smoke && { stdout: 'inherit' as const, stderr: 'inherit' as const }) });
                    return yield* Effect.flatMap(fs.readFileString(outFile), (text) => Report.decode(text, suite, outFile, classes));
                });
                const count = Effect.fnUntraced(function* (at: string, label: string, selected: readonly string[], classes?: Report['classes']) {
                    const plain = yield* invoke(at, label, [...(smoke ? DRY : INSTRUCTION_FLAGS), ...selected], {}, classes);
                    const counted = Effect.gen(function* () {
                        const ledger = yield* invoke(at, `${label}.ledger`, [...(smoke ? DRY : LEDGER_FLAGS), ...selected], plain.environment, classes);
                        return yield* ledger.counting === 'false'
                            ? Effect.fail(
                                  NxError.of(
                                      {
                                          _tag: 'Refused',
                                          detail: 'the counting process loaded no interposer, so it counts nothing',
                                          findings: [
                                              Record.toEntries(plain.environment)
                                                  .map((row) => row.join('='))
                                                  .join(', '),
                                          ],
                                      },
                                      suite,
                                  ),
                              )
                            : Effect.succeed(plain.beside(ledger).counts);
                    });
                    const uncounted = Effect.as(Console.log(`${suite}: ${label} reads no allocations, as its build has no interposer`), plain.counts);
                    return yield* Record.isEmptyReadonlyRecord(plain.environment) ? uncounted : counted;
                });
                const measure = paired ? (at: string, label: string, selected: readonly string[], classes?: Report['classes']) => invoke(at, label, [...ONCE, `--benchmark_min_time=${minTime}s`, `--benchmark_min_warmup_time=${minWarmupTime}`, ...selected], {}, classes) : count;
                const explain = (cases: readonly { readonly name: string; readonly lines: readonly string[] }[]) =>
                    Effect.forEach(
                        cases.filter(({ lines }) => lines.length > 0),
                        ({ name, lines }) => Console.log([name, ...lines].join('\n    ')),
                        { discard: true },
                    );
                const compare = Effect.fnUntraced(function* (first: Report, { sha, at }: Effect.Success<typeof parent>) {
                    const commit = sha.slice(0, 10);
                    const pair = (label: string, index: number, selected: readonly string[]) => {
                        const base = measure(at, `${label}.base`, selected, first.classes);
                        const head = measure(root, `${label}.head`, selected, first.classes);
                        return index % 2 === 0 ? Effect.all({ head, base }) : Effect.all({ base, head });
                    };
                    const previous = yield* measure(at, 'screen.base', [], first.classes);
                    const rest = yield* Effect.forEach(Array.makeBy(SCREENED_PAIRS[mode], (index) => index).slice(1), (index) => pair('screen', index, []));
                    const screened = Comparison.align([{ base: previous, head: first }, ...rest], sha);
                    const { compared, names } = Comparison.moved(policy, screened, mode);
                    yield* Effect.forEach(screened.added, (name) => Console.log(`${name}: ${commit} measures no such case`), { discard: true });
                    yield* Console.log(`${suite} against ${commit}: ${compared} ${paired ? 'timings' : 'counts'} compared, cases moved beyond tolerance: ${names.length} of ${screened.head.benchmarks.length}${names.length === 0 ? '' : ', measuring them again'}`);
                    yield* Array.match(names, {
                        onEmpty: () => Effect.void,
                        onNonEmpty: Effect.fnUntraced(function* (suspects) {
                            const selected = [`--benchmark_filter=^(${suspects.map((name) => name.replaceAll(POSIX_OPERATORS, (operator) => `\\${operator}`)).join('|')})$`];
                            const times = Number.max(1, policy.required(Comparison.only(screened.head, suspects), mode));
                            const pairs = yield* Effect.forEach(
                                Array.makeBy(times, (index) => index),
                                (index) => pair('confirm', index, selected),
                            );
                            const confirmed = Comparison.align(pairs, sha);
                            const last = Array.lastNonEmpty(pairs);
                            yield* explain(
                                suspects.map((name) => {
                                    const thrown = pairs.flatMap(({ base, head }) => [base, head].flatMap(({ notes }) => notes[name]?.thrown ?? []));
                                    return { name, lines: [...(thrown.length === 0 ? [] : [`${thrown.length} timings thrown away: ${Array.dedupe(thrown).join(', ')}`]), ...Comparison.causes(last.base.sites(name), last.head.sites(name))] };
                                }),
                            );
                            yield* Array.match(Comparison.unmeasured(confirmed.head, mode), {
                                onEmpty: () => Effect.void,
                                onNonEmpty: (findings) => Effect.fail(NxError.of({ _tag: 'Refused', detail: 'no pair kept a measurement', findings }, suite)),
                            });
                            const baselinesDir = join(outFolder, 'parent');
                            const verdict = Effect.gen(function* () {
                                yield* confirmed.base.writeAtomic(Suite.resolvePath({ directory: baselinesDir, ecosystem: 'cpp', suite, ...confirmed.base.host }));
                                yield* Effect.flatMap(BenchGate.open({ ...shared, baselinesDir }), ({ check }) => check(confirmed.head));
                            });
                            yield* paired ? gate.compare(confirmed.base, confirmed.head) : verdict;
                        }),
                    });
                });
                const first = yield* measure(root, 'head', []);
                yield* Array.match(paired ? first.conditions : [], {
                    onEmpty: () => Effect.void,
                    onNonEmpty: (findings) => Effect.fail(NxError.of({ _tag: 'Refused', detail: 'a timed run needs nominal thermal state, external power, and Low Power Mode off', findings }, suite)),
                });
                const file = smoke || paired || partial || gating.baselinesDir === undefined ? undefined : Suite.resolvePath({ directory: resolve(root, gating.baselinesDir), ecosystem: 'cpp', suite, cpuCores: availableParallelism(), ...first.suite.host });
                const recorded = file !== undefined && (gating.updateBaseline || (yield* fs.exists(file)));
                const unrecorded = Effect.gen(function* () {
                    yield* Effect.flatMap(BenchGate.open({ ...shared, artifact, diagnostic: true }), ({ check }) => check(first.suite));
                    yield* paired ? Effect.void : Console.log(`${suite}: ${partial ? 'a partial run has no baseline' : `no count baseline${file === undefined ? ' folder is set' : ` at ${file}, -c update records one`}`}. Comparing with the parent commit.`);
                    const held = yield* parent;
                    yield* (yield* fs.exists(join(held.at, executable))) ? compare(first, held) : Console.log(`${suite}: ${held.sha.slice(0, 10)} builds no ${executable}, so nothing compares with it`);
                });
                const located = Effect.flatMap(Suite.read(file ?? ''), (baseline) => explain(Option.toArray(baseline).flatMap((held) => Comparison.moved(policy, { base: held, head: first.suite }, mode).names.map((name) => ({ name, lines: Comparison.causes(Option.none(), first.sites(name)) })))));
                yield* smoke || recorded
                    ? Effect.tapError(
                          gate.measure((index) => (index === 0 ? Effect.succeed(first.suite) : Effect.map(measure(root, `head.${index}`, []), Struct.get('suite')))),
                          () => (recorded ? located : Effect.void),
                      )
                    : unrecorded;
            }),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runBench };
