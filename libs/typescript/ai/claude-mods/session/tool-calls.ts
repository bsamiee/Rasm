import type { Frozen, ToolCallInput, ToolCallResult } from 'claude-code';
import { Context, Data, DateTime, Effect, Exit, HashMap, Layer, Match, Option, Schema, SubscriptionRef } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const ENDED_TASK = /<task-id>(?<task>[^<]+)<\/task-id>(?:\n<[\-a-z]+>[^<]*<\/[\-a-z]+>)*?\n<status>(?<status>[^<]+)<\/status>/gv;

// --- [TYPES] ---------------------------------------------------------------------------

class ToolCallRecord extends Data.Class<{
    readonly call: string;
    readonly agent: Option.Option<string>;
    readonly tool: string;
    readonly command: Option.Option<string>;
    readonly outcome: 'running' | 'refused' | 'failed' | 'ended';
    readonly start: DateTime.Utc;
    readonly end: Option.Option<DateTime.Utc>;
    readonly commit: Option.Option<string>;
    readonly background: Option.Option<{ readonly task: string; readonly byUser: boolean }>;
    readonly programs: readonly { readonly program: string; readonly path: readonly string[]; readonly operands: readonly string[]; readonly cwd: Option.Option<string> }[];
    readonly changes: readonly { readonly path: string; readonly removed: boolean }[];
    readonly opaque: boolean;
}> {}
const ToolAnswer = Schema.Union([
    Schema.Struct({ tool: Schema.Literals(['Write', 'Edit']), result: Schema.Struct({ filePath: Schema.String, staged: Schema.optional(Schema.Boolean) }) }),
    Schema.Struct({ tool: Schema.Literal('NotebookEdit'), result: Schema.Struct({ notebook_path: Schema.String, error: Schema.optional(Schema.String) }) }),
    Schema.Struct({ tool: Schema.Literal('Bash'), result: Schema.Struct({ gitOperation: Schema.optional(Schema.Struct({ commit: Schema.optional(Schema.Struct({ sha: Schema.String })) })), backgroundTaskId: Schema.optional(Schema.String), backgroundedByUser: Schema.optional(Schema.Boolean) }) }),
]);

const AnalyzeCommand = Context.Reference<(command: string, agentId?: string) => Effect.Effect<Pick<ToolCallRecord, 'changes' | 'opaque' | 'programs'>>>('@rasm/claude-mods/session/tool-calls/AnalyzeCommand', { defaultValue: () => () => Effect.succeed({ programs: [], changes: [], opaque: true }) });

class ToolCalls extends Context.Service<ToolCalls>()('@rasm/claude-mods/session/tool-calls/ToolCalls', {
    make: Effect.gen(function* () {
        const records = yield* SubscriptionRef.make(HashMap.empty<string, ToolCallRecord>());
        const updateRecord = (call: string, facts: Partial<ToolCallRecord>) =>
            SubscriptionRef.update(
                records,
                HashMap.modify(call, (record) => new ToolCallRecord({ ...record, ...facts })),
            );
        return {
            records,
            track: Effect.fnUntraced(function* <E, R>(e: Frozen<ToolCallInput>, run: Effect.Effect<ToolCallResult, E, R>) {
                const start = yield* DateTime.now;
                const { tool, tool_use_id: call, agentId } = e;
                const command = e.tool === 'Bash' ? Option.some(e.command) : Option.none<string>();
                const record = new ToolCallRecord({ call, agent: Option.fromUndefinedOr(agentId), tool, command, outcome: 'running', start, end: Option.none(), commit: Option.none(), background: Option.none(), programs: [], changes: [], opaque: true });
                const isFirst = yield* SubscriptionRef.modify(records, (held) => (HashMap.has(held, call) ? [false, held] : [true, HashMap.set(held, call, record)]));
                const recordEnd = Effect.fnUntraced(function* (exit: Exit.Exit<ToolCallResult, E>) {
                    const answer = Exit.getSuccess(exit);
                    const result = Option.filter(answer, ({ deny }) => deny === undefined);
                    const [end, analyzeCommand] = yield* Effect.all([DateTime.now, AnalyzeCommand]);
                    const read = yield* Option.map(Option.all({ command, result }), (held) => analyzeCommand(held.command, agentId)).pipe(Effect.transposeOption);
                    const { background = Option.none(), opaque = true, ...facts } = { ...Option.getOrUndefined(read), ...Option.getOrUndefined(Option.flatMap(result, reportOf(tool))) };
                    const isHarmless = Option.exists(answer, ({ deny, isReadOnly }) => deny !== undefined || isReadOnly === true);
                    const ending = Option.isSome(background) ? {} : { end: Option.some(end), outcome: Option.match(answer, { onNone: (): ToolCallRecord['outcome'] => 'failed', onSome: outcomeOf }) };
                    yield* updateRecord(call, { ...facts, ...ending, background, opaque: opaque && !isHarmless });
                });
                return yield* isFirst ? Effect.onExit(run, recordEnd) : run;
            }),
            endBackground: Effect.fnUntraced(function* (notification: string) {
                const end = yield* DateTime.now;
                const ended = new Map(notification.matchAll(ENDED_TASK).map(({ groups }) => [groups?.['task'], groups?.['status'] === 'completed' ? 'ended' : 'failed'] as const));
                yield* SubscriptionRef.update(
                    records,
                    HashMap.map((record) => {
                        const outcome = record.outcome === 'running' ? Option.flatMapNullishOr(record.background, ({ task }) => ended.get(task)) : Option.none();
                        return Option.match(outcome, { onNone: () => record, onSome: (found) => new ToolCallRecord({ ...record, outcome: found, end: Option.some(end) }) });
                    }),
                );
            }),
        };
    }),
}) {
    static readonly Record = ToolCallRecord;
    static readonly AnalyzeCommand = AnalyzeCommand;
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeToolAnswer = Schema.decodeUnknownOption(ToolAnswer);
const outcomeOf = Match.type<ToolCallResult>().pipe(
    Match.withReturnType<ToolCallRecord['outcome']>(),
    Match.when({ deny: Match.string }, () => 'refused'),
    Match.when({ isError: true }, () => 'failed'),
    Match.orElse(() => 'ended'),
);

const toFacts = Match.type<typeof ToolAnswer.Type>().pipe(
    Match.withReturnType<Partial<ToolCallRecord>>(),
    Match.discriminators('tool')({
        NotebookEdit: ({ result: { notebook_path: path, error } }) => ({ opaque: false, changes: error === undefined ? [{ path, removed: false }] : [] }),
        Bash: ({ result: { gitOperation, backgroundTaskId, backgroundedByUser } }) => ({ commit: Option.fromUndefinedOr(gitOperation?.commit?.sha), background: Option.map(Option.fromUndefinedOr(backgroundTaskId), (task) => ({ task, byUser: backgroundedByUser === true })) }),
    }),
    Match.orElse(({ result: { filePath, staged } }) => ({ opaque: false, changes: staged === true ? [] : [{ path: filePath, removed: false }] })),
);

const reportOf =
    (tool: string) =>
    (answer: ToolCallResult): Option.Option<Partial<ToolCallRecord>> =>
        answer.isError === true ? Option.none() : Option.map(decodeToolAnswer({ ...answer, tool }), toFacts);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ToolCalls };
