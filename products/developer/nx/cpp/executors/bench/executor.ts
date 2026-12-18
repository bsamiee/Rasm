import { availableParallelism } from 'node:os';
import { basename, join, resolve } from 'node:path';
import process from 'node:process';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { BenchGate } from '@rasm/benchmark/gate';
import { Policy } from '@rasm/benchmark/policy';
import { Suite } from '@rasm/benchmark/suite';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Console, Effect, FileSystem, Option, Record, Result, Schema, String, Struct } from 'effect';
import { CMakeTree } from '#/cmake-tree';
import { Report } from '#/executors/bench/report';

// --- [CONSTANTS] -----------------------------------------------------------------------

const GPU_DIAGNOSTICS = ['MTL_DEBUG_LAYER', 'MTL_SHADER_VALIDATION', 'MTL_CAPTURE_ENABLED', 'MTL_HUD_ENABLED'] as const;
const ONCE = ['--benchmark_dry_run=false', '--benchmark_repetitions=1'] as const;
const DRY = ['--benchmark_dry_run=true'] as const;
const INSTRUCTION_FLAGS = [...ONCE, '--benchmark_min_time=0.05s', '--benchmark_min_warmup_time=0.01'] as const;
const LEDGER_FLAGS = [...ONCE, '--benchmark_min_time=16x', '--benchmark_min_warmup_time=0.001'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const refuse = (findings: readonly string[], detail: string, subject: string) => Array.match(findings, { onEmpty: () => Effect.void, onNonEmpty: (items) => Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail, findings: items }, subject)) });

const buildTree = (workspaceRoot: string, tree: string, projectRoot: string, presets: readonly (typeof CMakeTree.PresetStep.Type)[]) => {
    const source = new CMakeTree({ workspaceRoot, tree });
    return Effect.forEach(
        presets,
        Effect.fnUntraced(function* ({ configure, build }) {
            const configured = yield* source.configure(configure);
            yield* build === undefined
                ? Effect.void
                : configured.member(projectRoot).targets.pipe(
                      Effect.fromResult,
                      Effect.flatMap((names) => configured.build(build, names, [])),
                  );
        }, Effect.scoped),
        { discard: true },
    );
};

const evaluateParent = Effect.fnUntraced(function* ({ base, head, policy, suite, commit }: { readonly base: Suite; readonly head: Suite; readonly policy: Policy; readonly suite: string; readonly commit: string }) {
    const sharedNames = new Set(Array.intersection(head.benchmarks.map(Struct.get('name')), base.benchmarks.map(Struct.get('name'))));
    const [sharedHead, added] = Array.partition(head.benchmarks, (e) => (sharedNames.has(e.name) ? Result.succeed(e) : Result.fail(e)));
    yield* Effect.forEach(added, ({ name }) => Console.log(`${name}: ${commit} measures no such case`), { discard: true });
    const evaluation = policy.evaluateSuite(new Suite({ ...base, benchmarks: base.benchmarks.filter(({ name }) => sharedNames.has(name)) }), new Suite({ ...head, benchmarks: sharedHead }), 'stored');
    yield* Effect.forEach(evaluation.comparisons, (row) => Console.log(Policy.formatComparison(row)), { discard: true });
    yield* Array.isReadonlyArrayNonEmpty(sharedHead) ? Policy.accept(evaluation, suite, 'stored') : Effect.void;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const runBench = executor(
    Schema.Struct({
        tree: Schema.String.annotate({ description: 'Folder of the presets file, relative to the workspace root' }),
        presets: Schema.Array(CMakeTree.PresetStep).check(Schema.isMinLength(1)).annotate({ description: 'Configure presets (and optional cmake --build arguments) run before benchmarking' }),
        executables: Schema.Array(Schema.String).check(Schema.isMinLength(1)).annotate({ description: 'Built benchmark executable paths relative to the workspace root' }),
        outputDir: Schema.String.annotate({ description: 'Directory relative to the workspace root where benchmark JSON outputs are written' }),
        paired: executor.defaulted(Schema.Boolean, false, 'Compares timing of alternating fresh processes from the merge base and the current workspace'),
        baseRef: executor.defaulted(Schema.NonEmptyString, 'origin/main', 'Ref whose merge base with HEAD a paired run measures as its base'),
        minTime: executor.defaulted(Schema.Finite.check(Schema.isGreaterThan(0)), 0.1, 'Seconds each case runs in one timed process'),
        minWarmupTime: executor.defaulted(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)), 0.05, 'Seconds each case warms up in one timed process'),
        ...BenchGate.options({ alpha: 0.05, minDeltaRatio: 0.05, instructionMinDeltaRatio: 0.01, noiseFloorNs: 0, allocTolerance: 0.01, allocToleranceBytes: 64 }),
        smoke: executor.defaulted(Schema.Boolean, false, 'Runs Google Benchmark dry-run verification without baseline gating or updates'),
    }).annotate({ description: 'Builds Release Google Benchmark executables, gates their counts against a committed baseline or the parent commit, and compares timing as paired builds' }),
    function* ({ tree, presets, executables, outputDir, paired, baseRef, minTime, minWarmupTime, smoke, __unparsed__: words, ...gating }, { root, project }) {
        yield* refuse(
            GPU_DIAGNOSTICS.filter((name) => !smoke && !['', '0', undefined].includes(process.env[name])),
            'a measured run refuses Metal validation, capture, and HUD variables',
            project.name,
        );
        const fs = yield* FileSystem.FileSystem;
        const policy = new Policy(Struct.pick(gating, Struct.keys(Policy.thresholds)));
        const outFolder = join(root, outputDir);
        const layout = BenchGate.layout(project.data.root);
        yield* buildTree(root, tree, project.data.root, presets);
        yield* fs.makeDirectory(outFolder, { recursive: true });
        const parent = yield* Effect.cached(
            Effect.gen(function* () {
                const { stdout } = yield* run(['git', 'status', '--porcelain', '--untracked-files=normal'], { cwd: root });
                const parentRef = String.isEmpty(stdout) ? 'HEAD^' : 'HEAD';
                const { sha, tree: at } = yield* BenchGate.base({ root, ref: paired ? baseRef : parentRef });
                yield* Effect.when(buildTree(at, tree, project.data.root, presets), fs.exists(join(at, project.data.root)));
                return { sha, at };
            }),
        );
        const timedFlags = [...ONCE, `--benchmark_min_time=${minTime}s`, `--benchmark_min_warmup_time=${minWarmupTime}`];
        yield* Effect.validate(
            executables,
            Effect.fnUntraced(function* (executable) {
                const suite = basename(executable).replace(/\.exe$/iv, '');
                const partial = words.length > 0 && !gating.updateBaseline;
                const invoke = Effect.fnUntraced(function* (at: string, label: string, flags: readonly string[], counting: Record.ReadonlyRecord<string, string>, classes?: Report['classes']) {
                    const outFile = join(outFolder, `${suite}.${label}.json`);
                    yield* fs.remove(outFile, { force: true });
                    yield* run([join(at, executable), ...words, ...flags, `--benchmark_out=${outFile}`, '--benchmark_out_format=json'], { cwd: at, env: counting, extendEnv: true, ...(smoke && { stdout: 'inherit' as const, stderr: 'inherit' as const }) });
                    return yield* Effect.flatMap(fs.readFileString(outFile), (text) => Report.decode(text, suite, outFile, classes));
                });
                const count = Effect.fnUntraced(function* (at: string, label: string, classes?: Report['classes']) {
                    const plain = yield* invoke(at, label, smoke ? DRY : INSTRUCTION_FLAGS, {}, classes);
                    const envFindings = [
                        Record.toEntries(plain.environment)
                            .map((r) => r.join('='))
                            .join(', '),
                    ];
                    return yield* Record.isEmptyReadonlyRecord(plain.environment)
                        ? Effect.as(Console.log(`${suite}: ${label} reads no allocations, as its build has no interposer`), plain.counts)
                        : Effect.flatMap(invoke(at, `${label}.ledger`, smoke ? DRY : LEDGER_FLAGS, plain.environment, classes), (ledger) =>
                              ledger.counting === 'false' ? Effect.fail(BenchmarkError.of({ _tag: 'Refused', detail: 'the counting process loaded no interposer, so it counts nothing', findings: envFindings }, suite)) : Effect.succeed(plain.beside(ledger).counts),
                          );
                });
                const measure = paired ? (at: string, label: string, classes?: Report['classes']) => invoke(at, label, timedFlags, {}, classes) : count;
                const first = yield* measure(root, 'head');
                yield* refuse(paired ? first.conditions : [], 'a timed run needs nominal thermal state, external power, and Low Power Mode off', suite);
                const file =
                    smoke || paired || partial
                        ? undefined
                        : layout.pipe(
                              Option.map(({ baselines }) => Suite.resolvePath({ directory: resolve(root, baselines), ecosystem: 'cpp', suite, cpuCores: availableParallelism(), ...first.suite.host })),
                              Option.getOrUndefined,
                          );
                const recorded = file !== undefined && (gating.updateBaseline || (yield* fs.exists(file)));
                const gate = yield* BenchGate.open({ root, project: project.data.root, ecosystem: 'cpp', suite, artifact: join(outFolder, `${suite}.suite.json`), ...gating, ...(smoke || paired || partial || !recorded ? { diagnostic: true } : { words }) });
                const headRound = (index: number) => (index === 0 ? Effect.succeed(first.suite) : Effect.map(measure(root, `head.${index}`), Struct.get('suite')));
                yield* smoke || recorded
                    ? gate.measure(headRound).pipe(
                          Effect.tapError(() =>
                              recorded
                                  ? Effect.forEach(
                                        first.suite.benchmarks.map(({ name }) => ({ name, lines: first.causes(name) })).filter(({ lines }) => lines.length > 0),
                                        ({ name, lines }) => Console.log([name, ...lines].join('\n    ')),
                                        { discard: true },
                                    )
                                  : Effect.void,
                          ),
                      )
                    : Effect.gen(function* () {
                          yield* gate.check(first.suite);
                          yield* paired ? Effect.void : Console.log(`${suite}: ${partial ? 'a partial run has no baseline' : `no count baseline${file === undefined ? ' folder is set' : ` at ${file}, -c update records one`}`}. Comparing with the parent commit.`);
                          const { sha, at } = yield* parent;
                          const commit = sha.slice(0, 10);
                          const hasBase = yield* fs.exists(join(at, executable));
                          const baseRound = (index: number) => Effect.map(measure(at, `base.${index}`, first.classes), Struct.get('suite'));
                          const compareBase = paired
                              ? gate.paired({ base: baseRound, head: headRound, baseCommit: sha })
                              : BenchGate.paired({ base: baseRound, head: headRound, baseCommit: sha, required: (r) => gate.required(r, 'stored') }).pipe(Effect.flatMap((pair) => evaluateParent({ ...pair, policy, suite, commit })));
                          yield* hasBase ? compareBase : Console.log(`${suite}: ${commit} builds no ${executable}, so nothing compares with it`);
                      });
            }),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { runBench };
