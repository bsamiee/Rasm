import { SearchError } from '@rasm/search/errors';
import { Array, Context, Effect, Formatter, Function, Option, Record, Ref, Schema } from 'effect';
import { McpSchema, McpServer, type Tool, type Toolkit } from 'effect/ai';
import { RpcGroup } from 'effect/rpc';
import { ToolCall } from '#/protocol/tool-call';

// --- [MODELS] --------------------------------------------------------------------------

const isCallToolResult = Schema.is(McpSchema.CallToolResult);
const isJsonObject = Schema.is(Schema.JsonObject);
const Rpcs = RpcGroup.make(McpSchema.ListTools, McpSchema.CallTool.setPayload(Schema.Struct({ ...McpSchema.CallTool.payloadSchema.fields, context: Schema.Struct({ clientId: Schema.Int, protocolVersion: Schema.String, clientCapabilities: McpSchema.ClientCapabilities }) })));

// --- [COMPOSITION] ---------------------------------------------------------------------

const PeerTools = {
    Rpcs,
    toLayer: <Served extends Record.ReadonlyRecord<string, Tool.Any & { readonly parametersSchema: Schema.Decoder<unknown>; readonly successSchema: Schema.Encoder<unknown> }>>(toolkit: Toolkit.Toolkit<Served>) =>
        Rpcs.toLayer(
            Effect.gen(function* () {
                const [server, registered] = yield* Effect.all([McpServer.McpServer.make, Ref.make<Record.ReadonlyRecord<string, Parameters<McpServer.McpServer['Service']['addTool']>[0]>>({})]);
                yield* ToolCall.register(toolkit).pipe(Effect.provideService(McpServer.McpServer, McpServer.McpServer.of({ ...server, addTool: (entry) => Ref.update(registered, Record.set(entry.tool.name, entry)) })));
                const rows = yield* Ref.get(registered);
                return {
                    'tools/list': () => Effect.succeed(McpSchema.ListToolsResult.make({ tools: Record.collect(rows, (_, { tool }) => tool) })),
                    'tools/call': Effect.fnUntraced(function* ({ name, arguments: given, context, _meta }) {
                        const registration = yield* Option.match(Record.get(rows, name), { onNone: () => McpSchema.InvalidParams.make({ message: SearchError.of({ subject: 'tool', query: Option.some(name), candidates: Record.keys(rows) }).message }), onSome: Effect.succeed });
                        const blocks = yield* Ref.make(Array.empty<McpSchema.ContentBlock>());
                        const outcome = yield* registration.handle(given).pipe(
                            Effect.updateContext((request: Context.Context<McpSchema.McpRequestContext>) => Context.merge(registration.services ?? Context.empty(), request)),
                            Effect.provideService(McpSchema.McpRequestContext, McpSchema.McpRequestContext.of({ ...context, requestMetadata: _meta })),
                            Effect.provideService(ToolCall, { ...ToolCall.defaultValue(), add: (block) => Ref.update(blocks, Array.append(block)) }),
                            Effect.filterOrFail(isCallToolResult, () => McpSchema.InternalError.make({ message: `${name}: client input unsupported over peer RPC` })),
                        );
                        return McpSchema.CallToolResult.make({
                            ...outcome,
                            content: Array.appendAll(isJsonObject(outcome.structuredContent) ? Function.pipe(Formatter.formatJson(outcome.structuredContent), (raw) => outcome.content.filter((block) => block.type !== 'text' || block.text !== raw)) : outcome.content, yield* Ref.get(blocks)),
                        });
                    }),
                };
            }),
        ),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { PeerTools };
