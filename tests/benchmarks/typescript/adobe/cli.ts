import { join, resolve } from 'node:path';
import { layerUndici } from '@effect/platform-node/NodeHttpClient';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { BenchGate } from '@rasm/nx/benchmark/gate';
import { Suite } from '@rasm/nx/benchmark/suite';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Effect, FileSystem, Layer, Schema, Struct } from 'effect';
import { McpClient, McpProtocol } from 'effect/ai';
import { Command, Flag } from 'effect/cli';
import { AtelierSession } from '#/session';
import { suites } from '#/suites';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORKSPACE = resolve(import.meta.dirname, '../../../..');
const THRESHOLDS = { alpha: 0.05, minDeltaRatio: 0.08, instructionMinDeltaRatio: 0.01, noiseFloorNs: 1_000_000, tailRatio: 0.15, allocTolerance: 0.05, allocToleranceBytes: 4_194_304 };
const MEASURED = { warmup: 1, iterations: 6, cycles: 25 };
const PLANS = { default: MEASURED, update: MEASURED, smoke: { warmup: 0, iterations: 1, cycles: 3 } };

// --- [MODELS] --------------------------------------------------------------------------

const Servers = Schema.fromJsonString(Schema.Struct({ mcpServers: Schema.Struct({ atelier: Schema.Struct({ url: Schema.NonEmptyString }) }) }));

// --- [ENTRY] ---------------------------------------------------------------------------

runMain(
    Command.make(
        'adobe-bench',
        {
            suite: Flag.Literals('suite', ['all', ...Struct.keys(suites)]).pipe(Flag.withDefault('all'), Flag.withDescription('Host suite to measure')),
            mode: Flag.Literals('mode', Struct.keys(PLANS)).pipe(Flag.withDefault('default'), Flag.withDescription('Compare with the baseline, record one, or run each workload once')),
            forceBaselineReset: Flag.Boolean('forceBaselineReset').pipe(Flag.withDefault(false), Flag.withDescription('Record a baseline looser than the committed one')),
        },
        Effect.fnUntraced(function* ({ suite, mode, forceBaselineReset }) {
            yield* Effect.forEach(
                suite === 'all' ? Struct.keys(suites) : [suite],
                Effect.fnUntraced(function* (name) {
                    const gate = yield* BenchGate.open({
                        root: WORKSPACE,
                        ecosystem: 'adobe',
                        suite: name,
                        diagnostic: mode === 'smoke',
                        artifact: join(WORKSPACE, '.artifacts/bench/adobe', `${name}.json`),
                        ...NxWorkspace.benchmarkPaths({ root: NxWorkspace.relativize(WORKSPACE, import.meta.dirname) }),
                        ...THRESHOLDS,
                        updateBaseline: mode === 'update',
                        forceBaselineReset,
                    });
                    const benchmarks = yield* suites[name].measure.pipe(Effect.scoped, Effect.provide(AtelierSession.layer(suites[name].application, PLANS[mode])));
                    yield* Schema.decodeEffect(Suite)({ ecosystem: 'adobe', suite: name, benchmarks }).pipe(Effect.flatMap(gate.check));
                }),
                { discard: true },
            );
        }),
    ).pipe(
        Command.withDescription('Measure Photoshop, InDesign, Illustrator, and Acrobat workloads through Atelier'),
        Command.run({ version: '0.1.0' }),
        Effect.provide(
            Layer.unwrap(
                FileSystem.FileSystem.use((fs) => fs.readFileString(join(WORKSPACE, 'plugins/shared/adobe/.mcp.json'))).pipe(
                    Effect.flatMap(Schema.decodeEffect(Servers)),
                    Effect.map(({ mcpServers: { atelier } }) => McpClient.layerHttp({ name: 'rasm-bench-adobe', version: '0.1.0', url: atelier.url, protocol: McpProtocol.v2026_07_28 })),
                ),
            ).pipe(Layer.provide(layerUndici), Layer.provideMerge(layer)),
        ),
    ),
);
