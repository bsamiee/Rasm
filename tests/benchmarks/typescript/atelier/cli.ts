import { join } from 'node:path';
import { layerUndici } from '@effect/platform-node/NodeHttpClient';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { BenchCli } from '@rasm/bench/cli';
import { Effect, FileSystem, Layer, Schema, Struct } from 'effect';
import { McpClient, McpProtocol } from 'effect/ai';
import { searchForWorkspaceRoot } from 'vite';
import { AtelierSession } from '#/session';
import { suites } from '#/suites';

// --- [CONSTANTS] -----------------------------------------------------------------------

const modes = { default: 'gated', update: 'update', smoke: 'diagnostic' } as const;
const MEASURED = { warmup: 1, iterations: 6, cycles: 25 };
const PLANS = { default: MEASURED, update: MEASURED, smoke: { warmup: 0, iterations: 1, cycles: 3 } };

// --- [MODELS] --------------------------------------------------------------------------

const Servers = Schema.fromJsonString(Schema.Struct({ mcpServers: Schema.Struct({ atelier: Schema.Struct({ url: Schema.NonEmptyString }) }) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

if (import.meta.main) {
    runMain(
        BenchCli.make({
            project: import.meta.dirname,
            name: 'atelier-bench',
            description: 'Measure Photoshop, InDesign, Illustrator, and Acrobat workloads through Atelier',
            ecosystem: 'adobe',
            suites: Struct.keys(suites),
            modes,
            measure: ({ suite, mode }) => suites[suite].measure.pipe(Effect.scoped, Effect.provide(AtelierSession.layer(suites[suite].application, PLANS[mode]))),
        }).pipe(
            Effect.provide(
                Layer.unwrap(
                    FileSystem.FileSystem.use((fs) => fs.readFileString(join(searchForWorkspaceRoot(import.meta.dirname), 'plugins/shared/adobe/.mcp.json'))).pipe(
                        Effect.flatMap(Schema.decodeEffect(Servers)),
                        Effect.map(({ mcpServers: { atelier } }) => McpClient.layerHttp({ name: 'rasm-bench-atelier', version: '0.1.0', url: atelier.url, protocol: McpProtocol.v2026_07_28 })),
                    ),
                ).pipe(Layer.provide(layerUndici), Layer.provideMerge(layer)),
            ),
        ),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { modes };
