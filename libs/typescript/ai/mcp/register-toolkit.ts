import { Array, Context, Effect, Option, Record, Schema, Struct } from 'effect';
import { McpSchema, McpServer, Tool, Toolkit } from 'effect/ai';
import { Annotations } from '#/annotations';
import { ToolCall } from '#/tool-call';

// --- [OPERATIONS] ----------------------------------------------------------------------

const registerToolkit = <Tools extends Record.ReadonlyRecord<string, Tool.Any & { readonly parametersSchema: Schema.Decoder<unknown>; readonly successSchema: Schema.Encoder<unknown> }>>(
    toolkit: Toolkit.Toolkit<Tools>,
    { descriptions = {}, annotations = Context.empty() }: { readonly descriptions?: { readonly [Name in keyof Tools]?: string } | undefined; readonly annotations?: Context.Context<never> | undefined } = {},
): Effect.Effect<void, never, McpServer.McpServer | McpServer.ToolkitRequirements<Tools>> => {
    const decoders = Record.map(toolkit.tools, (tool) => Schema.decodeUnknownEffect(Schema.toCodecJson(tool.parametersSchema), { errors: 'all', onExcessProperty: 'error' }));
    const strict = toolkit.pipe(
        Struct.lambda<<Definitions extends Record.ReadonlyRecord<string, Tool.Any>>(source: Toolkit.Toolkit<Definitions>) => Toolkit.Toolkit<Definitions>>((source) =>
            Toolkit.make(...Record.collect(source.tools, (_, tool) => (Tool.isDynamic(tool) || Tool.getStrictMode(tool) !== undefined ? tool : tool.annotate(Tool.Strict, true)))),
        ),
    );
    return McpServer.registerToolkit(strict).pipe(
        Effect.updateService(McpServer.McpServer, (server) =>
            McpServer.McpServer.of({
                ...server,
                addTool: (registration) => {
                    const { name, description } = registration.tool;
                    const decode = Option.getOrUndefined(Record.get(decoders, name));
                    const lines = [description, Option.getOrUndefined(Record.get<string, string | undefined>(descriptions, name))].filter((line) => line !== undefined);
                    return server.addTool({
                        ...registration,
                        annotations: Context.mergeAll(Context.make(Annotations.ResultLimit, Annotations.ResultLimit.defaultValue()), registration.annotations, annotations),
                        tool: Array.isArrayNonEmpty(lines) ? McpSchema.Tool.make({ ...registration.tool, description: lines.join('\n') }) : registration.tool,
                        handle: (payload: Schema.JsonObject) =>
                            Effect.catchTag(
                                registration.handle(payload),
                                'InvalidParams',
                                (error) =>
                                    decode?.(payload).pipe(
                                        Effect.mapError(({ issue }) => ToolCall.invalidParams(issue)),
                                        Effect.andThen(Effect.fail(error)),
                                    ) ?? Effect.fail(error),
                            ),
                    });
                },
            }),
        ),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { registerToolkit };
