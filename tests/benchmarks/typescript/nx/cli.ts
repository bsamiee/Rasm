import { join, resolve } from 'node:path';
import { chdir } from 'node:process';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { createProjectGraphAsync } from '@nx/devkit';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { run } from '@rasm/process/child/run';
import { benchmarkHost } from '@rasm/testing/nx/host';
import { Array, Console, Effect, FileSystem, Formatter, Match, Record, Schema, Struct } from 'effect';
import { Command, Flag } from 'effect/cli';
import { readNxJson } from 'nx/src/config/nx-json';
import type { Context } from '#/context';
import { Mode } from '#/mode';
import { policies } from '#/policies';
import { affectedSuite } from '#/suites/affected';
import { cacheSuite } from '#/suites/cache';
import { conformanceSuite } from '#/suites/conformance';
import { daemonHasherSuite } from '#/suites/daemon-hasher';
import { graphSuite } from '#/suites/graph';
import { microSuite } from '#/suites/micro';
import { pluginsSuite } from '#/suites/plugins';
import { runnerSuite } from '#/suites/runner';
import { sensitivitySuite } from '#/suites/sensitivity';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORKSPACE = resolve(import.meta.dirname, '../../../..');
const SUITES = {
    graph: { _tag: 'Standalone', run: graphSuite.run, policy: policies.cli },
    plugins: { _tag: 'Graph', run: pluginsSuite.run, policy: policies.cli },
    'daemon-hasher': { _tag: 'Graph', run: daemonHasherSuite.run, policy: policies.cli },
    cache: { _tag: 'Graph', run: cacheSuite.run, policy: policies.cli },
    affected: { _tag: 'Graph', run: affectedSuite.run, policy: policies.cli },
    runner: { _tag: 'Graph', run: runnerSuite.run, policy: policies.cli },
    conformance: { _tag: 'Graph', run: conformanceSuite.run, policy: policies.cli },
    micro: { _tag: 'Standalone', run: microSuite.run, policy: policies.micro },
    sensitivity: { _tag: 'Standalone', run: sensitivitySuite.run, policy: policies.cli },
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const runner = Command.make(
    'nx-bench',
    {
        suite: Flag.Literals('suite', ['all', ...Struct.keys(SUITES)]).pipe(Flag.withDefault('all'), Flag.withDescription('Benchmark suite to execute (all suites run serially)')),
        mode: Flag.Literals('mode', Mode.literals).pipe(Flag.withDefault('default'), Flag.withDescription('Capture, compare, ratchet, profile, or smoke mode')),
        compareUnbatched: Flag.Boolean('compare-unbatched').pipe(Flag.withDefault(false), Flag.withDescription('Measure the unbatched executor control as well')),
    },
    Effect.fnUntraced(function* ({ suite, mode, compareUnbatched }) {
        yield* Effect.sync(() => chdir(WORKSPACE));
        const fs = yield* FileSystem.FileSystem;
        const artifactDir = join(WORKSPACE, '.artifacts/bench/nx');
        yield* fs.makeDirectory(artifactDir, { recursive: true });
        const profileDir = join(artifactDir, 'profiles');
        if (mode === 'profile') {
            yield* fs.makeDirectory(profileDir, { recursive: true });
        }
        const base = { workspaceRoot: WORKSPACE, mode, compareUnbatched, ...(mode === 'profile' && { profileDir }) } as const;
        const context = yield* Effect.cached(
            Effect.gen(function* () {
                const graph = yield* Effect.tryPromise({ try: () => createProjectGraphAsync({ exitOnError: false }), catch: NxError.from({ _tag: 'Refused', detail: 'could not construct benchmark project graph' }, WORKSPACE) });
                return { ...base, graph, nxJson: readNxJson(WORKSPACE) } satisfies Context;
            }),
        );
        const commit = yield* run(['git', 'rev-parse', '--short', 'HEAD'], { cwd: WORKSPACE }).pipe(Effect.map(({ stdout }) => stdout.trim()));
        const host = yield* benchmarkHost(commit);
        const selected = suite === 'all' ? Struct.keys(SUITES) : [suite];
        yield* Effect.forEach(
            selected,
            Effect.fnUntraced(function* (name) {
                const selectedSuite = SUITES[name];
                const result = yield* Match.value(selectedSuite).pipe(
                    Match.tag('Standalone', ({ run: execute }) => execute(base)),
                    Match.tag('Graph', ({ run: execute }) =>
                        Effect.gen(function* () {
                            return yield* execute(yield* context);
                        }),
                    ),
                    Match.exhaustive,
                );
                const candidate = yield* Schema.decodeEffect(Suite)({ ecosystem: 'nx', suite: name, host, benchmarks: result.benchmarks });
                yield* fs.writeFileString(join(artifactDir, `${name}.details.json`), `${Formatter.formatJson(result.details, { space: 4 })}\n`);
                const baselineFile = Suite.resolvePath({ directory: join(WORKSPACE, 'tests/benchmarks/baselines'), ecosystem: candidate.ecosystem, suite: candidate.suite });
                yield* candidate.writeAtomic(join(artifactDir, `${candidate.suite}.json`));
                const findings = [
                    ...(candidate.benchmarks.length === 0 ? ['no benchmark entries'] : []),
                    ...candidate.erroredEntries().map(({ benchmark, message }) => `${benchmark}: ${message}`),
                    ...candidate.benchmarks.flatMap(({ name: workload, metrics, digest }) => [...(Record.isEmptyReadonlyRecord(metrics) ? [`${workload}: no sample series`] : []), ...(digest === undefined || digest.length === 0 ? [`${workload}: no verification digest`] : [])]),
                    ...Record.keys(Record.filter(Array.groupBy(candidate.benchmarks, Struct.get('name')), (entries) => entries.length > 1)).map((workload) => `${workload}: duplicate benchmark entry`),
                ];
                if (Array.isReadonlyArrayNonEmpty(findings)) {
                    return yield* NxError.of({ _tag: 'Refused', detail: 'invalid benchmark coverage', ...(Array.isReadonlyArrayNonEmpty(findings) && { findings }) }, candidate.suite);
                }
                if (mode === 'default' || mode === 'ci' || mode === 'update') {
                    yield* BenchGate.run({
                        root: WORKSPACE,
                        policy: selectedSuite.policy,
                        baselineFile,
                        candidate,
                        ledgerPath: join(WORKSPACE, 'tests/benchmarks/ledger/decision.tsv'),
                        updateBaseline: mode === 'update',
                        forceBaselineReset: false,
                    });
                }
                yield* Console.log(`${candidate.suite}: ${candidate.benchmarks.length} workloads (${mode})`);
            }),
            { discard: true },
        );
    }, Effect.scoped),
).pipe(Command.withDescription('Measure Nx graph, plugin, daemon, cache, affected, batch, conformance and in-process workloads'), Command.run({ version: '0.1.0' }));

// --- [ENTRY] ---------------------------------------------------------------------------

runMain(runner.pipe(Effect.provide(layer)));
