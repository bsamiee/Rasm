import { join, resolve } from 'node:path';
import { chdir } from 'node:process';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { createProjectGraphAsync } from '@nx/devkit';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { benchmarkPaths } from '@rasm/nx/benchmark/paths';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxError } from '@rasm/nx/errors';
import { paths } from '@rasm/nx/workspace/paths';
import { Console, Effect, FileSystem, Formatter, Match, Schema, Struct } from 'effect';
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

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORKSPACE = resolve(import.meta.dirname, '../../../..');
const SUITES = {
    graph: { _tag: 'Standalone', run: graphSuite.run, thresholds: policies.cli },
    plugins: { _tag: 'Graph', run: pluginsSuite.run, thresholds: policies.cli },
    'daemon-hasher': { _tag: 'Graph', run: daemonHasherSuite.run, thresholds: policies.cli },
    cache: { _tag: 'Graph', run: cacheSuite.run, thresholds: policies.cli },
    affected: { _tag: 'Graph', run: affectedSuite.run, thresholds: policies.cli },
    runner: { _tag: 'Graph', run: runnerSuite.run, thresholds: policies.cli },
    conformance: { _tag: 'Graph', run: conformanceSuite.run, thresholds: policies.cli },
    micro: { _tag: 'Standalone', run: microSuite.run, thresholds: policies.micro },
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
        const committed = benchmarkPaths({ root: paths.relativize(WORKSPACE, import.meta.dirname) });
        const selected = yield* Effect.forEach(suite === 'all' ? Struct.keys(SUITES) : [suite], (name) =>
            BenchGate.open({ root: WORKSPACE, ecosystem: 'nx', suite: name, diagnostic: mode === 'profile' || mode === 'smoke', artifact: join(artifactDir, `${name}.json`), ...committed, ...SUITES[name].thresholds, updateBaseline: mode === 'update' }).pipe(Effect.map((gate) => ({ name, gate }))),
        );
        yield* Effect.forEach(
            selected,
            Effect.fnUntraced(function* ({ name, gate }) {
                const result = yield* Match.value(SUITES[name]).pipe(
                    Match.tag('Standalone', ({ run }) => run(base)),
                    Match.tag('Graph', ({ run }) =>
                        Effect.gen(function* () {
                            return yield* run(yield* context);
                        }),
                    ),
                    Match.exhaustive,
                );
                yield* fs.writeFileString(join(artifactDir, `${name}.details.json`), `${Formatter.formatJson(result.details, { space: 4 })}\n`);
                const benchmarks = result.benchmarks.map((entry) => (entry.digest === undefined || entry.digest.length === 0 ? { error: 'no verification digest', ...entry } : entry));
                yield* Schema.decodeEffect(Suite)({ ecosystem: 'nx', suite: name, benchmarks }).pipe(Effect.flatMap(gate.check));
                yield* Console.log(`${name}: ${benchmarks.length} workloads (${mode})`);
            }),
            { discard: true },
        );
    }, Effect.scoped),
).pipe(Command.withDescription('Measure Nx graph, plugin, daemon, cache, affected, batch, conformance and in-process workloads'), Command.run({ version: '0.1.0' }));

// --- [ENTRY] ---------------------------------------------------------------------------

runMain(runner.pipe(Effect.provide(layer)));
