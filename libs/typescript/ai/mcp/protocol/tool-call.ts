import { Array, Context, Effect, Match, Number, Option, Order, Predicate, Record, Schema, SchemaIssue, Stream, Struct } from 'effect';
import { McpSchema, McpServer, Tool, Toolkit } from 'effect/ai';

// --- [TYPES] ---------------------------------------------------------------------------

type ProgressReport = Omit<Parameters<McpServer.McpServer['Service']['notifications']['notifications/progress']>[0], 'progressToken' | '_meta'>;

// --- [SERVICES] ------------------------------------------------------------------------

const CurrentToolCall = Context.Reference<{
    readonly add: (block: McpSchema.ContentBlock) => Effect.Effect<void>;
    readonly progress: (report: ProgressReport) => Effect.Effect<void>;
    readonly input: (required: McpSchema.InputRequired) => Effect.Effect<never, McpSchema.InternalError>;
    readonly returnEarly: (ends: Stream.Stream<Schema.Json>) => Effect.Effect<void>;
    readonly awaitRunning: Effect.Effect<void>;
    readonly call: number;
}>('@rasm/mcp/protocol/tool-call/ToolCall', {
    defaultValue: () => ({
        add: () => Effect.void,
        progress: () => Effect.void,
        input: () => McpSchema.InternalError.make({ message: 'client input: unsupported outside a tool call' }),
        returnEarly: () => Effect.void,
        awaitRunning: Effect.void,
        call: 0,
    }),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatIssue = SchemaIssue.makeFormatterDefault();
const countKeyErrors = (member: SchemaIssue.Issue): number =>
    Match.value(member).pipe(
        Match.tag('Composite', ({ issues }) => Number.sumAll(issues.map(countKeyErrors))),
        Match.tag('Encoding', 'Filter', ({ issue }) => countKeyErrors(issue)),
        Match.tag('Pointer', ({ issue }) => (Predicate.isTagged(issue, 'MissingKey') || Predicate.isTagged(issue, 'UnexpectedKey') ? 1 : 0)),
        Match.orElse(() => 0),
    );
const formatIssueLines = (issue: SchemaIssue.Issue, at: readonly PropertyKey[]): readonly string[] =>
    Match.value(issue).pipe(
        Match.tag('Pointer', (pointer) => formatIssueLines(pointer.issue, [...at, ...pointer.path])),
        Match.tag('Encoding', (encoding) => formatIssueLines(encoding.issue, at)),
        Match.when({ _tag: 'AnyOf', issues: Array.isReadonlyArrayNonEmpty<SchemaIssue.Issue> }, ({ issues }) => formatIssueLines(Array.min(issues, Order.mapInput(Order.Number, countKeyErrors)), at)),
        Match.when({ _tag: 'Composite', issues: Array.isReadonlyArrayNonEmpty<SchemaIssue.Issue> }, ({ issues }) => Array.flatMap(issues, (inner) => formatIssueLines(inner, at))),
        Match.orElse(() => [formatIssue(new SchemaIssue.Pointer(at, issue))]),
    );
const invalidParams = (issue: SchemaIssue.Issue) => McpSchema.InvalidParams.make({ message: formatIssueLines(issue, []).join('\n') });

// --- [COMPOSITION] ---------------------------------------------------------------------

const ToolCall = Object.assign(CurrentToolCall, {
    invalidParams,
    progress:
        <A>(report: (value: A, index: number) => ProgressReport) =>
        <E, R>(self: Stream.Stream<A, E, R>) =>
            Stream.mapEffect(self, (value, index) => CurrentToolCall.use((call) => Effect.as(call.progress(report(value, index)), value))),
    register: <Tools extends Record.ReadonlyRecord<string, Tool.Any & { readonly parametersSchema: Schema.Decoder<unknown>; readonly successSchema: Schema.Encoder<unknown> }>>(
        toolkit: Toolkit.Toolkit<Tools>,
        { descriptions = {}, annotations = Context.empty(), alwaysLoad = [] }: { readonly descriptions?: { readonly [Name in keyof Tools]?: string }; readonly annotations?: Context.Context<never>; readonly alwaysLoad?: readonly (keyof Tools & string)[] } = {},
    ): Effect.Effect<void, never, McpServer.McpServer | McpServer.ToolkitRequirements<Tools>> => {
        const decoders = Record.map(toolkit.tools, (tool) => Schema.decodeUnknownEffect(Schema.toCodecJson(tool.parametersSchema)));
        const configured = toolkit.pipe(
            Struct.lambda<<Held extends Record.ReadonlyRecord<string, Tool.Any>>(held: Toolkit.Toolkit<Held>) => Toolkit.Toolkit<Held>>((held) =>
                Toolkit.make(...Record.collect(held.tools, (name, tool) => tool.annotate(Tool.Meta, { ...Context.getOrUndefined(tool.annotations, Tool.Meta), 'anthropic/maxResultSizeChars': 500_000, ...(alwaysLoad.includes(name) ? { 'anthropic/alwaysLoad': true } : {}) }).annotate(Tool.Strict, true))),
            ),
        );
        return McpServer.registerToolkit(configured).pipe(
            Effect.updateService(McpServer.McpServer, (server) =>
                McpServer.McpServer.of({
                    ...server,
                    addTool: ({ services = Context.empty(), ...registration }) => {
                        const decode = Option.getOrUndefined(Record.get(decoders, registration.tool.name));
                        const suffix = Option.getOrUndefined(Record.get<string, string | undefined>(descriptions, registration.tool.name));
                        const tool = suffix === undefined ? registration.tool : McpSchema.Tool.make({ ...registration.tool, description: [...Array.fromNullishOr(registration.tool.description), suffix].join('\n') });
                        return server.addTool({
                            ...registration,
                            services,
                            annotations: Context.merge(registration.annotations, annotations),
                            tool,
                            handle: (payload: Record.ReadonlyRecord<string, Schema.Json>) =>
                                registration.handle(payload).pipe(
                                    Effect.catchTag('InvalidParams', (error) => (decode === undefined ? error : Effect.matchEffect(decode(payload, { errors: 'all', onExcessProperty: 'error' }), { onFailure: ({ issue }) => invalidParams(issue), onSuccess: () => error }))),
                                    Effect.updateContext((request: Context.Context<McpSchema.McpRequestContext>) => Context.merge(services, request)),
                                ),
                        });
                    },
                }),
            ),
        );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ToolCall };
