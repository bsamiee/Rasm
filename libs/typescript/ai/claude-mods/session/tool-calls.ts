import type { Args, Frozen, ToolCallInput, ToolCallResult } from 'claude-code';
import { Context, Data, DateTime, Effect, Exit, HashMap, Layer, Match, Option, Schema, SubscriptionRef } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const NOTIFIED_TASK = /<task-id>(?<task>[^<]+)<\/task-id>/v;

// --- [TYPES] ---------------------------------------------------------------------------

class ToolCallRecord extends Data.Class<{
    readonly call: string;
    readonly agent: Option.Option<string>;
    readonly tool: string;
    readonly command: Option.Option<string>;
    readonly start: DateTime.Utc;
    readonly end: Option.Option<DateTime.Utc>;
    readonly commit: Option.Option<string>;
    readonly background: Option.Option<{ readonly task: string; readonly byUser: boolean }>;
    readonly programs: readonly { readonly program: string; readonly path: readonly string[]; readonly operands: readonly string[]; readonly cwd: Option.Option<string> }[];
    readonly changes: readonly { readonly path: string; readonly removed: boolean }[];
}> {}
const ToolAnswer = Schema.Union([
    Schema.Struct({ tool: Schema.Literals(['Write', 'Edit']), result: Schema.Struct({ filePath: Schema.String, staged: Schema.optional(Schema.Boolean) }) }),
    Schema.Struct({ tool: Schema.Literal('NotebookEdit'), result: Schema.Struct({ notebook_path: Schema.String, error: Schema.optional(Schema.String) }) }),
    Schema.Struct({ tool: Schema.Literal('Bash'), result: Schema.Struct({ gitOperation: Schema.optional(Schema.Struct({ commit: Schema.optional(Schema.Struct({ sha: Schema.String })) })), backgroundTaskId: Schema.optional(Schema.String), backgroundedByUser: Schema.optional(Schema.Boolean) }) }),
]);

const Commands = Context.Reference<(command: string, agentId?: string) => Effect.Effect<Pick<ToolCallRecord, 'changes' | 'programs'>>>('@rasm/claude-mods/session/tool-calls/commands', { defaultValue: () => () => Effect.succeed({ programs: [], changes: [] }) });

class ToolCalls extends Context.Service<ToolCalls>()('@rasm/claude-mods/session/tool-calls/ToolCalls', {
    make: Effect.gen(function* () {
        const records = yield* SubscriptionRef.make(HashMap.empty<string, ToolCallRecord>());
        const amend = (call: string, facts: Partial<ToolCallRecord>) =>
            SubscriptionRef.update(
                records,
                HashMap.modify(call, (record) => new ToolCallRecord({ ...record, ...facts })),
            );
        return {
            records,
            track: Effect.fnUntraced(function* <E, R>(e: Frozen<ToolCallInput>, run: Effect.Effect<ToolCallResult, E, R>) {
                const start = yield* DateTime.now;
                const { tool, tool_use_id: call } = e;
                const command = e.tool === 'Bash' ? Option.some(e.command) : Option.none<string>();
                const record = new ToolCallRecord({ call, agent: Option.fromUndefinedOr(e.agentId), tool, command, start, end: Option.none(), commit: Option.none(), background: Option.none(), programs: [], changes: [] });
                const isFirst = yield* SubscriptionRef.modify(records, (held) => (HashMap.has(held, call) ? [false, held] : [true, HashMap.set(held, call, record)]));
                const settle = Effect.fnUntraced(function* (exit: Exit.Exit<ToolCallResult, E>) {
                    const ran = Option.filter(Exit.getSuccess(exit), ({ deny }) => deny === undefined);
                    const [end, readCommand] = yield* Effect.all([DateTime.now, Commands]);
                    const parsed = yield* Option.match(Option.all({ command, ran }), { onNone: () => Effect.succeed({ programs: [], changes: [] }), onSome: (held) => readCommand(held.command, e.agentId) });
                    const reported = Option.getOrElse(Option.flatMap(ran, readAnswer(tool)), (): Reported => ({}));
                    yield* amend(call, { ...parsed, ...reported, end: Option.isSome(reported.background ?? Option.none()) ? Option.none() : Option.some(end), changes: [...(reported.changes ?? []), ...parsed.changes] });
                });
                return yield* isFirst ? Effect.onExit(run, settle) : run;
            }),
            endBackground: ({ origin, text }: Pick<Frozen<Args<'prompt.submit'>>, 'origin' | 'text'>) =>
                Effect.flatMap(DateTime.now, (end) => {
                    const task = origin.kind === 'task-notification' ? NOTIFIED_TASK.exec(text)?.groups?.['task'] : undefined;
                    return SubscriptionRef.update(
                        records,
                        HashMap.map((record) => (Option.isNone(record.end) && Option.exists(record.background, (held) => held.task === task) ? new ToolCallRecord({ ...record, end: Option.some(end) }) : record)),
                    );
                }),
        };
    }),
}) {
    static readonly Commands = Commands;
    static readonly layer = Layer.effect(this, this.make);
}

type Reported = Partial<Pick<ToolCallRecord, 'background' | 'changes' | 'commit'>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeToolAnswer = Schema.decodeUnknownOption(ToolAnswer);

const toReported = Match.type<typeof ToolAnswer.Type>().pipe(
    Match.withReturnType<Reported>(),
    Match.discriminators('tool')({
        NotebookEdit: ({ result: { notebook_path: path, error } }) => (error === undefined ? { changes: [{ path, removed: false }] } : {}),
        Bash: ({ result: { gitOperation, backgroundTaskId, backgroundedByUser } }) => ({ commit: Option.fromUndefinedOr(gitOperation?.commit?.sha), background: Option.map(Option.fromUndefinedOr(backgroundTaskId), (task) => ({ task, byUser: backgroundedByUser === true })) }),
    }),
    Match.orElse(({ result: { filePath, staged } }) => (staged === true ? {} : { changes: [{ path: filePath, removed: false }] })),
);

const readAnswer =
    (tool: string) =>
    (answer: ToolCallResult): Option.Option<Reported> =>
        Option.map(answer.isError === true ? Option.none() : decodeToolAnswer({ ...answer, tool }), toReported);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ToolCalls };
