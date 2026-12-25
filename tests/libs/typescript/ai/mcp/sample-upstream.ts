import process from 'node:process';
import { runMain } from '@effect/platform-node/NodeRuntime';
import { layer } from '@effect/platform-node/NodeStdio';
import { Array, Effect, Layer, Logger, Number, Record, Ref, Schedule, Schema } from 'effect';
import { McpProtocol, McpSchema, McpServer } from 'effect/ai';

// --- [COMPOSITION] ---------------------------------------------------------------------

const protocols = Array.filter(Record.values(McpProtocol), ({ protocolVersion }) => protocolVersion === process.argv[2]);
const tools = Layer.unwrap(
    Effect.map(Ref.make(0), (listings) => {
        const heldOverListings = Ref.get(listings).pipe(Effect.flatMap((start) => Ref.get(listings).pipe(Effect.repeat({ until: (count) => count > start + 12, schedule: Schedule.spaced('1 millis') }))));
        return McpServer.toolSource({
            owns: (name) => name === 'hold',
            list: Effect.as(Ref.update(listings, Number.increment), [McpSchema.Tool.make({ name: 'hold', inputSchema: { type: 'object', properties: {} } })]),
            call: () => Effect.as(heldOverListings, McpSchema.CallToolResult.make({ content: [McpSchema.TextContent.make({ text: 'released' })] })),
        });
    }),
);
const template = Layer.effectDiscard(McpServer.registerResource`sample://notes/${McpSchema.param('id', Schema.String)}`({ name: 'note', content: (_, id) => Effect.succeed(`note ${id}`) }));
const server = Layer.merge(tools, template).pipe(
    Layer.provideMerge(Array.match(protocols, { onEmpty: () => Layer.empty, onNonEmpty: (spoken) => McpServer.layerStdio({ name: 'sample-upstream', version: '1.0.0', protocols: spoken }) })),
    Layer.provide([McpServer.McpServer.layer, layer, Layer.succeed(Logger.LogToStderr, true)]),
);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

runMain(Layer.launch(server));
