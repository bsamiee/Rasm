import { SearchError } from '@rasm/search/errors';
import { Context, Effect, Record, Ref, Schema } from 'effect';
import { McpSchema, McpServer, type Toolkit } from 'effect/ai';
import { RpcGroup } from 'effect/rpc';
import { Annotations } from '#/annotations';
import { registerToolkit } from '#/register-toolkit';
import { ToolCall } from '#/tool-call';

// --- [TYPES] ---------------------------------------------------------------------------

class PeerTools extends RpcGroup.make(McpSchema.ListTools, McpSchema.CallTool.setPayload(Schema.Struct({ ...McpSchema.CallTool.payloadSchema.fields, context: Schema.Struct({ clientId: Schema.Int, protocolVersion: Schema.String, clientCapabilities: McpSchema.ClientCapabilities }) }))) {
    static readonly toolkit = <Tools extends Parameters<typeof registerToolkit>[0]['tools']>(toolkit: Toolkit.Toolkit<Tools>, options?: Parameters<typeof registerToolkit<Tools>>[1]) =>
        PeerTools.toLayer(
            Effect.gen(function* () {
                const [server, registered] = yield* Effect.all([McpServer.McpServer.make, Ref.make<Record.ReadonlyRecord<string, Parameters<McpServer.McpServer['Service']['addTool']>[0]>>({})]);
                yield* registerToolkit(toolkit, options).pipe(Effect.provideService(McpServer.McpServer, McpServer.McpServer.of({ ...server, addTool: (entry) => Ref.update(registered, Record.set(entry.tool.name, entry)) })));
                const rows = yield* Ref.get(registered);
                return {
                    'tools/list': () => Effect.succeed(McpSchema.ListToolsResult.make({ tools: Record.collect(rows, (_, { tool, annotations }) => McpSchema.Tool.make({ ...tool, _meta: { ...Annotations.meta(annotations), ...tool._meta } })) })),
                    'tools/call': Effect.fnUntraced(function* ({ name, arguments: args, context, _meta }) {
                        const registration = yield* Effect.fromOption(Record.get(rows, name), () => McpSchema.InvalidParams.make({ message: SearchError.from({ _tag: 'Missing' }, 'tool', { query: name, candidates: Record.keys(rows) })().message }));
                        return yield* registration.handle(args).pipe(
                            Effect.updateContext((request: Context.Context<McpSchema.McpRequestContext>) => Context.merge(registration.services ?? Context.empty(), request)),
                            Effect.provideService(McpSchema.McpRequestContext, McpSchema.McpRequestContext.of({ ...context, requestMetadata: _meta })),
                            ToolCall.withContent(),
                            Effect.filterOrFail(isCallToolResult, () => McpSchema.InternalError.make({ message: `${name}: client input unsupported over peer RPC` })),
                        );
                    }),
                };
            }),
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isCallToolResult = Schema.is(McpSchema.CallToolResult);

// --- [EXPORTS] -------------------------------------------------------------------------

export { PeerTools };
