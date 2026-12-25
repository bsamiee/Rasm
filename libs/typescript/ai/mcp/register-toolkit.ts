import { Array, Context, Effect, Option, Record, Schema, Struct } from 'effect';
import { McpSchema, McpServer, Tool, Toolkit } from 'effect/ai';
import { Annotations } from '#/annotations';
import { ToolCall } from '#/tool-call';

// --- [OPERATIONS] ----------------------------------------------------------------------

const registerToolkit = <Tools extends Record.ReadonlyRecord<string, Tool.Any & { readonly parametersSchema: Schema.Decoder<unknown>; readonly successSchema: Schema.Encoder<unknown> }>>(
    toolkit: Toolkit.Toolkit<Tools>,
    { descriptions = {}, annotations = Context.empty() }: { readonly descriptions?: { readonly [Name in keyof Tools]?: string } | undefined; readonly annotations?: Context.Context<never> | undefined } = {},
): Effect.Effect<void, never, McpServer.McpServer | McpServer.ToolkitRequirements<Tools>> => {
    const decoders = Record.map(toolkit.tools, (tool) => Schema.decodeUnknownEffect(Schema.toCodecJson(tool.parametersSchema)));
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
                    const explain = (payload: Record.ReadonlyRecord<string, Schema.Json>, invalidParams: McpSchema.InvalidParams) =>
                        Option.match(Record.get(decoders, name), {
                            onNone: () => Effect.fail(invalidParams),
                            onSome: (decode) => Effect.matchEffect(decode(payload, { errors: 'all', onExcessProperty: 'error' }), { onFailure: ({ issue }) => Effect.fail(ToolCall.invalidParams(issue)), onSuccess: () => Effect.fail(invalidParams) }),
                        });
                    return server.addTool({
                        ...registration,
                        annotations: Context.make(Annotations.ResultLimit, Annotations.ResultLimit.defaultValue()).pipe(Context.merge(registration.annotations), Context.merge(annotations)),
                        tool: McpSchema.Tool.make({
                            ...registration.tool,
                            ...Array.match(
                                [description, Record.get<string, string | undefined>(descriptions, name).pipe(Option.getOrUndefined)].filter((line) => line !== undefined),
                                { onEmpty: () => ({}), onNonEmpty: (lines) => ({ description: lines.join('\n') }) },
                            ),
                        }),
                        handle: (payload: Record.ReadonlyRecord<string, Schema.Json>) => Effect.catchTag(registration.handle(payload), 'InvalidParams', (invalidParams) => explain(payload, invalidParams)),
                    });
                },
            }),
        ),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { registerToolkit };
