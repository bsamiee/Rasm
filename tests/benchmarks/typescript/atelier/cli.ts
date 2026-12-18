import { join } from 'node:path';
import { layerUndici } from '@effect/platform-node/NodeHttpClient';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeServices';
import { runBenchmarks } from '@rasm/bench/runner';
import { Effect, FileSystem, Layer, Schema } from 'effect';
import { McpClient, McpProtocol } from 'effect/ai';
import { searchForWorkspaceRoot } from 'vite';
import { suites } from '#/suites';

// --- [CONSTANTS] -----------------------------------------------------------------------

const modes = { default: 'gated', update: 'update', smoke: 'diagnostic' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Servers = Schema.fromJsonString(Schema.Struct({ mcpServers: Schema.Struct({ atelier: Schema.Struct({ url: Schema.NonEmptyString }) }) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

if (import.meta.main) {
    runMain(
        runBenchmarks({ project: import.meta.dirname, ecosystem: 'adobe', modes, suites }).pipe(
            Effect.provide(
                Layer.unwrap(
                    FileSystem.FileSystem.use((fs) => fs.readFileString(join(searchForWorkspaceRoot(import.meta.dirname), 'plugins/shared/adobe/.mcp.json'))).pipe(
                        Effect.flatMap(Schema.decodeEffect(Servers)),
                        Effect.map(({ mcpServers: { atelier } }) => McpClient.layerHttp({ name: 'atelier-benchmark', version: '0.1.0', url: atelier.url, protocol: McpProtocol.v2026_07_28 })),
                    ),
                ).pipe(Layer.provide(layerUndici), Layer.provideMerge(layer)),
            ),
        ),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { modes };
