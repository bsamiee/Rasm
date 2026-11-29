import { Unmatched } from '@rasm/search/unmatched';
import { Array, Effect, Option, Record, Ref, Schema, Struct } from 'effect';
import { McpSchema, McpServer, type Tool, type Toolkit } from 'effect/ai';
import { RpcGroup } from 'effect/rpc';
import { registerToolkit, ToolCall } from '#/toolkit';

// --- [MODELS] --------------------------------------------------------------------------

const Rpcs = RpcGroup.make(
    McpSchema.ListTools,
    McpSchema.CallTool.setPayload(Schema.Struct({ ...McpSchema.CallTool.payloadSchema.fields, context: Schema.Struct({ clientId: Schema.Int, protocolVersion: Schema.String, clientCapabilities: McpSchema.ClientCapabilities }).annotate({ description: 'Request context of the linked server call' }) })),
);
const LinkedTools = {
    Rpcs,
    toLayer: <Served extends Record.ReadonlyRecord<string, Tool.Any & { readonly parametersSchema: Schema.Decoder<unknown> }>>(toolkit: Toolkit.Toolkit<Served>) =>
        Rpcs.toLayer(
            Effect.gen(function* () {
                const [server, registered] = yield* Effect.all([McpServer.McpServer.make, Ref.make<Record.ReadonlyRecord<string, Parameters<McpServer.McpServer['Service']['addTool']>[0]>>({})]);
                yield* registerToolkit(toolkit).pipe(Effect.provideService(McpServer.McpServer, McpServer.McpServer.of({ ...server, addTool: (options) => Ref.update(registered, Record.set(options.tool.name, options)) })));
                const rows = yield* Ref.get(registered);
                return {
                    'tools/list': () => Effect.succeed(McpSchema.ListToolsResult.make({ tools: Record.collect(rows, (_, { tool }) => tool) })),
                    'tools/call': Effect.fnUntraced(function* ({ name, arguments: given, context, _meta }) {
                        const [registration, blocks] = yield* Effect.all([Effect.fromOption(Record.get(rows, name), () => McpSchema.InvalidParams.make({ message: Unmatched.of({ subject: 'tool', query: Option.some(name), candidates: Record.keys(rows) }).message })), Ref.make(Array.empty<McpSchema.ContentBlock>())]);
                        const result = yield* registration.handle(given).pipe(
                            Effect.provideService(McpSchema.McpRequestContext, McpSchema.McpRequestContext.of({ ...context, requestMetadata: _meta })),
                            Effect.provideService(ToolCall, { ...ToolCall.defaultValue(), add: (block) => Ref.update(blocks, Array.append(block)) }),
                            Effect.filterOrFail(Schema.is(McpSchema.CallToolResult), () => McpSchema.InternalError.make({ message: `${name} asked for client input, which a link does not carry` })),
                        );
                        return McpSchema.CallToolResult.make(Struct.evolve(result, { content: Array.appendAll(yield* Ref.get(blocks)) }));
                    }),
                };
            }),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { LinkedTools };
