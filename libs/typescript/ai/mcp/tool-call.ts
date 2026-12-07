import { Format } from '@rasm/format/format';
import { Query } from '@rasm/search/query';
import { encode } from '@toon-format/toon';
import { Array, Context, Effect, Formatter, Function, Match, Number, Option, Order, Predicate, Record, Result, Schema, SchemaAST, SchemaIssue, Stream, Struct } from 'effect';
import { McpSchema, McpServer, Tool, Toolkit } from 'effect/ai';

// --- [TYPES] ---------------------------------------------------------------------------

type ProgressReport = Omit<Parameters<McpServer.McpServer['Service']['notifications']['notifications/progress']>[0], 'progressToken' | '_meta'>;

// --- [SERVICES] ------------------------------------------------------------------------

const CurrentToolCall = Context.Reference<{
    readonly add: (block: McpSchema.ContentBlock) => Effect.Effect<void>;
    readonly progress: (report: ProgressReport) => Effect.Effect<void>;
    readonly input: (required: McpSchema.InputRequired) => Effect.Effect<never, McpSchema.InternalError>;
    readonly returnEarly: (ends: Stream.Stream<string>) => Effect.Effect<void>;
    readonly awaitRunning: Effect.Effect<void>;
    readonly call: number;
}>('@rasm/mcp/tool-call/ToolCall', {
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

const standardIssues = SchemaIssue.makeFormatterStandardSchemaV1();
const format = new Format({ locales: 'en', listFormat: { style: 'narrow' } });
const stringify = (value: unknown) => (Predicate.isString(value) ? value : encode(value));
const parameterPath = (segments: readonly (PropertyKey | { readonly key: PropertyKey })[]) =>
    Array.reduce(segments, '', (text, segment) =>
        Match.value(typeof segment === 'object' ? segment.key : segment).pipe(
            Match.when(Predicate.isNumber, (index) => `${text}[${index}]`),
            Match.when(() => text === '', String),
            Match.orElse((key) => `${text}.${String(key)}`),
        ),
    );
const nearestForms = (query: string, ast: SchemaAST.AST) => {
    const declared = SchemaAST.isObjects(ast) ? ast.propertySignatures : [];
    const forms = Array.flatMap(declared, ({ name, type }) => [
        { name: String(name), form: String(name) },
        ...Array.filterMap(SchemaAST.isUnion(type) ? type.types : [type], (member) => (SchemaAST.isLiteral(member) ? Result.succeed({ name: String(member.literal), form: `${String(name)}:${Formatter.format(member.literal)}` }) : Result.failVoid)),
    ]);
    const nearest = Query.default.index(forms, (form) => [form.name]).rank(query);
    if (Array.isReadonlyArrayNonEmpty(nearest)) {
        return `not a parameter, nearest ${format.list(Array.map(Array.take(nearest, 3), Struct.get('form')))}`;
    }
    return Array.isReadonlyArrayNonEmpty(declared) ? `not a parameter, takes ${format.list(Array.map(declared, ({ name }) => String(name)))}` : 'not a parameter, takes none';
};
const countKeyErrors = (member: SchemaIssue.Issue): number =>
    Match.value(member).pipe(
        Match.tag('Composite', ({ issues }) => Number.sumAll(issues.map(countKeyErrors))),
        Match.tag('Encoding', 'Filter', ({ issue }) => countKeyErrors(issue)),
        Match.tag('Pointer', ({ issue }) => (Predicate.isTagged(issue, 'MissingKey') || Predicate.isTagged(issue, 'UnexpectedKey') ? 1 : 0)),
        Match.orElse(() => 0),
    );
const formatIssueLines = (issue: SchemaIssue.Issue, at: readonly PropertyKey[]): readonly string[] =>
    Match.value(issue).pipe(
        Match.tag('Pointer', ({ path, issue: inner }) => {
            const next = [...at, ...path];
            if (Predicate.isTagged(inner, 'UnexpectedKey') || (Predicate.isTagged(inner, 'InvalidType') && SchemaAST.isNever(inner.ast))) {
                return [`${parameterPath(next)}: ${nearestForms(path.map(String).join('.'), inner.ast)}`];
            }
            return formatIssueLines(inner, next);
        }),
        Match.tag('Encoding', ({ issue: inner }) => formatIssueLines(inner, at)),
        Match.when({ _tag: 'AnyOf', issues: Array.isReadonlyArrayNonEmpty<SchemaIssue.Issue> }, ({ issues }) => formatIssueLines(Array.min(issues, Order.mapInput(Order.Number, countKeyErrors)), at)),
        Match.when({ _tag: 'Composite', issues: Array.isReadonlyArrayNonEmpty<SchemaIssue.Issue> }, ({ issues }) => Array.flatMap(issues, (inner) => formatIssueLines(inner, at))),
        Match.orElse(() =>
            Array.map(standardIssues(issue).issues, ({ path = [], message }) => {
                const segments = [...at, ...path];
                return Array.isReadonlyArrayEmpty(segments) ? message : `${parameterPath(segments)}: ${message}`;
            }),
        ),
    );
const invalidParams = (issue: SchemaIssue.Issue) => McpSchema.InvalidParams.make({ message: formatIssueLines(issue, []).join('\n') });
const progress =
    <A>(report: (value: A, index: number) => ProgressReport) =>
    <E, R>(self: Stream.Stream<A, E, R>) =>
        Stream.mapEffect(self, (value, index) => CurrentToolCall.use(({ progress: reportProgress }) => Effect.as(reportProgress(report(value, index)), value)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const register = <Tools extends Record.ReadonlyRecord<string, Tool.Any & { readonly parametersSchema: Schema.Decoder<unknown>; readonly successSchema: Schema.Encoder<unknown> }>>(
    toolkit: Toolkit.Toolkit<Tools>,
    { descriptions = {}, annotations = Context.empty(), alwaysLoad = [] }: { readonly descriptions?: { readonly [Name in keyof Tools]?: string }; readonly annotations?: Context.Context<never>; readonly alwaysLoad?: readonly (keyof Tools & string)[] } = {},
): Effect.Effect<void, never, McpServer.McpServer | McpServer.ToolkitRequirements<Tools>> => {
    const decoders = Record.map(toolkit.tools, (tool) => Schema.decodeUnknownEffect(Schema.toCodecJson(tool.parametersSchema)));
    const configured = toolkit.pipe(
        Struct.lambda<<Held extends Record.ReadonlyRecord<string, Tool.Any>>(held: Toolkit.Toolkit<Held>) => Toolkit.Toolkit<Held>>((held) =>
            Toolkit.make(...Record.collect(held.tools, (name, tool) => (alwaysLoad.includes(name) ? tool.annotate(Tool.Meta, { ...Context.getOrUndefined(tool.annotations, Tool.Meta), 'anthropic/alwaysLoad': true }) : tool).annotate(Tool.Strict, true))),
        ),
    );
    const content = Record.map(
        Record.filter(configured.tools, ({ successSchema }) => !Predicate.or(SchemaAST.isVoid, SchemaAST.isUndefined)(SchemaAST.toEncoded(successSchema.ast))),
        ({ successSchema }) => Function.flow(Schema.encodeUnknownSync(Schema.toCodecJson(successSchema)), stringify, (text) => [McpSchema.TextContent.make({ text })]),
    );
    return McpServer.registerToolkit(configured, { content }).pipe(
        Effect.updateService(McpServer.McpServer, (server) =>
            McpServer.McpServer.of({
                ...server,
                addTool: ({ services = Context.empty(), ...registration }) => {
                    const decode = Option.getOrUndefined(Record.get(decoders, registration.tool.name));
                    const suffix = Option.getOrUndefined(Record.get<string, string | undefined>(descriptions, registration.tool.name));
                    const tool = suffix === undefined ? registration.tool : McpSchema.Tool.make({ ...registration.tool, description: [...Array.fromNullishOr(registration.tool.description), suffix].join('; ') });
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
};
const ToolCall = Object.assign(CurrentToolCall, { format, invalidParams, progress, register, stringify });

// --- [EXPORTS] -------------------------------------------------------------------------

export { ToolCall };
