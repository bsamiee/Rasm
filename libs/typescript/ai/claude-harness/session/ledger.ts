import type { Action } from '@rasm/agent-policy/action';
import type { Invocation } from '@rasm/shell/invocation';
import type { Frozen, ToolCallInput, ToolCallResult } from 'claude-code';
import { Array, Context, Data, DateTime, Effect, HashMap, Layer, Match, Option, Ref, Schema, Struct, SubscriptionRef } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Command = Pick<Extract<Action, { readonly _tag: 'Shell' }>, 'command' | 'run'>;
type Facts = Partial<Pick<Use, 'end' | 'ran' | 'rules' | 'commit' | 'programs' | 'changes'>>;

// --- [MODELS] --------------------------------------------------------------------------

class Program extends Data.Class<{ readonly program: string; readonly path: readonly string[]; readonly operands: readonly string[]; readonly cwd: Option.Option<string> }> {}
class Change extends Data.Class<{ readonly path: string; readonly removed: boolean }> {}
class Use extends Data.Class<{
    readonly call: string;
    readonly agent: Option.Option<string>;
    readonly tool: string;
    readonly asked: Option.Option<Command>;
    readonly ran: Option.Option<Command>;
    readonly rules: readonly string[];
    readonly start: DateTime.Utc;
    readonly end: Option.Option<DateTime.Utc>;
    readonly commit: Option.Option<string>;
    readonly programs: readonly Program[];
    readonly changes: readonly Change[];
}> {}
const ToolAnswer = Schema.Union([
    Schema.Struct({ tool: Schema.Literals(['Write', 'Edit']), result: Schema.Struct({ filePath: Schema.String, staged: Schema.optional(Schema.Boolean) }) }),
    Schema.Struct({ tool: Schema.Literal('NotebookEdit'), result: Schema.Struct({ notebook_path: Schema.String, error: Schema.optional(Schema.String) }) }),
    Schema.Struct({ tool: Schema.Literal('Bash'), result: Schema.Struct({ gitOperation: Schema.optional(Schema.Struct({ commit: Schema.optional(Schema.Struct({ sha: Schema.String })) })) }) }),
]);

// --- [SERVICES] ------------------------------------------------------------------------

class Ledger extends Context.Service<Ledger>()('@rasm/claude-harness/session/ledger', {
    make: HashMap.empty<string, Use>().pipe(
        SubscriptionRef.make,
        Effect.map((uses) => ({
            uses,
            track: <E, R>(e: Frozen<ToolCallInput>, asked: Option.Option<Command>, run: Effect.Effect<ToolCallResult, E, R>) => trackUse(uses, e, asked, run),
            amend: (call: string, { invocations, ...facts }: Pick<Facts, 'ran' | 'rules'> & { readonly invocations?: readonly Invocation[] }) => applyFacts(uses, call, { ...facts, ...(invocations === undefined ? {} : parseInvocations(invocations)) }),
        })),
    ),
}) {
    static readonly Use = Use;
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const applyFacts = (uses: SubscriptionRef.SubscriptionRef<HashMap.HashMap<string, Use>>, call: string, facts: Facts) =>
    SubscriptionRef.updateSome(uses, (held) =>
        held.pipe(
            HashMap.get(call),
            Option.map((was) => HashMap.set(held, call, new Use({ ...was, ...facts, rules: [...was.rules, ...(facts.rules ?? [])], programs: [...was.programs, ...(facts.programs ?? [])], changes: [...was.changes, ...(facts.changes ?? [])] }))),
        ),
    );
const readResultFacts = (tool: string, answered: Option.Option<ToolCallResult>): Facts =>
    answered.pipe(
        Option.filter((result) => result.deny === undefined && result.isError !== true),
        Option.flatMap((result) => Schema.decodeUnknownOption(ToolAnswer)({ ...result, tool })),
        Option.match({
            onNone: () => ({}),
            onSome: (decoded) =>
                Match.value(decoded).pipe(
                    Match.discriminator('tool')('Write', 'Edit', ({ result: { filePath, staged } }): Facts => (staged === true ? {} : { changes: [new Change({ path: filePath, removed: false })] })),
                    Match.discriminator('tool')('NotebookEdit', ({ result: { notebook_path: path, error } }): Facts => (error === undefined ? { changes: [new Change({ path, removed: false })] } : {})),
                    Match.discriminator('tool')('Bash', ({ result: { gitOperation } }): Facts => (gitOperation?.commit === undefined ? {} : { commit: Option.some(gitOperation.commit.sha) })),
                    Match.exhaustive,
                ),
        }),
    );
const parseInvocations = (invocations: readonly Invocation[]): Facts => ({
    programs: Array.getSomes(invocations.map((invocation) => Option.map(invocation.name, (program) => new Program({ program, path: invocation.path, operands: Array.getSomes(invocation.operands.map(Struct.get('word')).map(Struct.get('text'))), cwd: invocation.cwd })))),
    changes: invocations.flatMap((invocation) => [...Array.getSomes(invocation.writes.map(Struct.get('text'))).map((path) => new Change({ path, removed: false })), ...Array.getSomes(invocation.deletes.map(Struct.get('text'))).map((path) => new Change({ path, removed: true }))]),
});
const claimUse = Effect.fnUntraced(function* (uses: SubscriptionRef.SubscriptionRef<HashMap.HashMap<string, Use>>, e: Frozen<ToolCallInput>, asked: Option.Option<Command>) {
    const start = yield* DateTime.now;
    const use = new Use({ call: e.tool_use_id, agent: Option.fromUndefinedOr(e.agentId), tool: e.tool, asked, ran: asked, rules: [], start, end: Option.none(), commit: Option.none(), programs: [], changes: [] });
    return yield* SubscriptionRef.modify(uses, (held) => (HashMap.has(held, use.call) ? [Option.none<string>(), held] : [Option.some(use.call), HashMap.set(held, use.call, use)]));
});
const trackUse = Effect.fnUntraced(function* <E, R>(uses: SubscriptionRef.SubscriptionRef<HashMap.HashMap<string, Use>>, e: Frozen<ToolCallInput>, asked: Option.Option<Command>, run: Effect.Effect<ToolCallResult, E, R>) {
    const captured = yield* Ref.make(Option.none<ToolCallResult>());
    yield* Effect.acquireRelease(claimUse(uses, e, asked), (owned) =>
        Option.match(owned, {
            onNone: () => Effect.void,
            onSome: (call) => Effect.all([DateTime.now, Ref.get(captured)]).pipe(Effect.flatMap(([now, result]) => applyFacts(uses, call, { ...readResultFacts(e.tool, result), end: Option.some(now) }))),
        }),
    );
    return yield* Effect.tap(run, (result) => Ref.set(captured, Option.some(result)));
}, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ledger };
