import { Array, Chunk, Context, Effect, Match, Number, Order, Predicate, Ref, Schema, SchemaIssue, Stream } from 'effect';
import { McpSchema, type McpServer } from 'effect/ai';

// --- [TYPES] ---------------------------------------------------------------------------

type Progress = Omit<Parameters<McpServer.McpServer['Service']['notifications']['notifications/progress']>[0], 'progressToken' | '_meta'>;

class ToolCall extends Context.Reference<{
    readonly call: number;
    readonly addContent: (block: McpSchema.ContentBlock) => Effect.Effect<void>;
    readonly progress: (report: Progress) => Effect.Effect<void>;
    readonly returnEarly: (ends: Stream.Stream<Schema.Json>) => Effect.Effect<void>;
    readonly awaitRunning: Effect.Effect<void>;
}>('@rasm/mcp/tool-call', { defaultValue: () => ({ call: 0, addContent: () => Effect.void, progress: () => Effect.void, returnEarly: () => Effect.void, awaitRunning: Effect.void }) }) {
    static readonly invalidParams = (issue: SchemaIssue.Issue) => McpSchema.InvalidParams.make({ message: formatLines(issue, []).join('\n') });

    static readonly withContent =
        (call: Omit<(typeof ToolCall)['Service'], 'addContent'> = ToolCall.defaultValue()) =>
        <E, R>(run: Effect.Effect<McpSchema.CallToolResult | McpSchema.InputRequired, E, R>) =>
            Effect.gen(function* () {
                const extra = yield* Ref.make(Chunk.empty<McpSchema.ContentBlock>());
                const result = yield* Effect.provideService(run, ToolCall, { ...call, addContent: (block) => Ref.update(extra, Chunk.append(block)) });
                const blocks = yield* Ref.get(extra);
                return Chunk.isEmpty(blocks) || isInputRequired(result) ? result : McpSchema.CallToolResult.make({ ...result, content: [...result.content, ...blocks] });
            });

    static readonly progress =
        <A>(report: (value: A, index: number) => Progress) =>
        <E, R>(self: Stream.Stream<A, E, R>): Stream.Stream<A, E, R> =>
            Stream.mapEffect(self, (value, index) => ToolCall.use((call) => Effect.as(call.progress(report(value, index)), value)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatIssue = SchemaIssue.makeFormatterDefault();
const isInputRequired = Schema.is(McpSchema.InputRequired);

const countKeyErrors = (member: SchemaIssue.Issue): number =>
    Match.value(member).pipe(
        Match.tag('Composite', ({ issues }) => Number.sumAll(issues.map(countKeyErrors))),
        Match.tag('Encoding', 'Filter', ({ issue }) => countKeyErrors(issue)),
        Match.tag('Pointer', ({ issue }) => (Predicate.isTagged(issue, 'MissingKey') || Predicate.isTagged(issue, 'UnexpectedKey') ? 1 : 0)),
        Match.orElse(() => 0),
    );

const formatLines = (issue: SchemaIssue.Issue, path: readonly PropertyKey[]): readonly string[] =>
    Match.value(issue).pipe(
        Match.tag('Pointer', (pointer) => formatLines(pointer.issue, [...path, ...pointer.path])),
        Match.tag('Encoding', (encoding) => formatLines(encoding.issue, path)),
        Match.when({ _tag: 'AnyOf', issues: Array.isReadonlyArrayNonEmpty<SchemaIssue.Issue> }, ({ issues }) => formatLines(Array.min(issues, Order.mapInput(Order.Number, countKeyErrors)), path)),
        Match.when({ _tag: 'Composite', issues: Array.isReadonlyArrayNonEmpty<SchemaIssue.Issue> }, ({ issues }) => issues.flatMap((inner) => formatLines(inner, path))),
        Match.orElse(() => [formatIssue(new SchemaIssue.Pointer(path, issue))]),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { ToolCall };
