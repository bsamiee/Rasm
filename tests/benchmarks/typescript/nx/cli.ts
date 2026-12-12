import { join, resolve } from 'node:path';
import { chdir } from 'node:process';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { createProjectGraphAsync } from '@nx/devkit';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { NxWorkspace } from '@rasm/nx/workspace';
import { ProbeFixture } from '@rasm/testing/nx/probe';
import { Effect, Schema, Struct } from 'effect';
import { Command, Flag } from 'effect/cli';
import { readNxJson } from 'nx/src/config/nx-json';
import { suites } from '#/suites';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORKSPACE = resolve(import.meta.dirname, '../../../..');
const THRESHOLDS = { alpha: 0.05, minDeltaRatio: 0.08, instructionMinDeltaRatio: 0.01, noiseFloorNs: 1_000_000, tailRatio: 0.15, allocTolerance: 0.05, allocToleranceBytes: 4_194_304 };

// --- [ENTRY] ---------------------------------------------------------------------------

runMain(
    Command.make(
        'nx-bench',
        {
            suite: Flag.Literals('suite', ['all', ...Struct.keys(suites)]).pipe(Flag.withDefault('all'), Flag.withDescription('Suite to measure')),
            mode: Flag.Literals('mode', ['default', 'update', 'profile', 'smoke']).pipe(Flag.withDefault('default'), Flag.withDescription('Compare with the baseline, record one, write CPU profiles and task traces, or run each workload once')),
            forceBaselineReset: Flag.Boolean('forceBaselineReset').pipe(Flag.withDefault(false), Flag.withDescription('Record a baseline looser than the committed one')),
        },
        Effect.fnUntraced(function* ({ suite, mode, forceBaselineReset }) {
            yield* Effect.sync(() => chdir(WORKSPACE));
            const artifacts = join(WORKSPACE, '.artifacts/bench/nx');
            const graph = yield* Effect.tryPromise({ try: () => createProjectGraphAsync({ exitOnError: false }), catch: NxError.from({ _tag: 'Refused', detail: 'could not construct the project graph' }, WORKSPACE) });
            const context = { workspace: WORKSPACE, graph, nxJson: readNxJson(WORKSPACE), probes: yield* ProbeFixture.select(graph), mode, profiles: join(artifacts, 'profiles') };
            yield* Effect.forEach(
                suite === 'all' ? Struct.keys(suites) : [suite],
                Effect.fnUntraced(function* (name) {
                    const gate = yield* BenchGate.open({
                        root: WORKSPACE,
                        ecosystem: 'nx',
                        suite: name,
                        diagnostic: mode === 'profile' || mode === 'smoke',
                        artifact: join(artifacts, `${name}.json`),
                        ...NxWorkspace.benchmarkPaths({ root: NxWorkspace.relativize(WORKSPACE, import.meta.dirname) }),
                        ...THRESHOLDS,
                        updateBaseline: mode === 'update',
                        forceBaselineReset,
                    });
                    const benchmarks = yield* suites[name](context);
                    yield* Schema.decodeEffect(Suite)({ ecosystem: 'nx', suite: name, benchmarks }).pipe(Effect.flatMap(gate.check));
                }),
                { discard: true },
            );
        }),
    ).pipe(Command.withDescription('Measure the Nx graph, cache, batch executors, and conformance rules of this workspace'), Command.run({ version: '0.1.0' }), Effect.provide(layer)),
);
