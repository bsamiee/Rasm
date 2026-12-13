import { Shell } from '@rasm/shell/shell';
import type { Frozen, ToolCallInput, ToolCallResult } from 'claude-code';
import { Array, Context, Data, DateTime, Effect, Function, HashMap, Layer, Match, Option, Ref, Result, Schema, Struct, SubscriptionRef } from 'effect';
import { Bash } from '#/session/bash';

// --- [TYPES] ---------------------------------------------------------------------------

type Facts = Partial<Pick<Use, 'commit' | 'programs' | 'changes'>>;

// --- [MODELS] --------------------------------------------------------------------------

class Use extends Data.Class<{
    readonly call: string;
    readonly agent: Option.Option<string>;
    readonly tool: string;
    readonly command: Option.Option<string>;
    readonly start: DateTime.Utc;
    readonly end: Option.Option<DateTime.Utc>;
    readonly commit: Option.Option<string>;
    readonly programs: readonly { readonly program: string; readonly path: readonly string[]; readonly operands: readonly string[]; readonly cwd: Option.Option<string> }[];
    readonly changes: readonly { readonly path: string; readonly removed: boolean }[];
}> {}
const ToolAnswer = Schema.Union([
    Schema.Struct({ tool: Schema.Literals(['Write', 'Edit']), result: Schema.Struct({ filePath: Schema.String, staged: Schema.optional(Schema.Boolean) }) }),
    Schema.Struct({ tool: Schema.Literal('NotebookEdit'), result: Schema.Struct({ notebook_path: Schema.String, error: Schema.optional(Schema.String) }) }),
    Schema.Struct({ tool: Schema.Literal('Bash'), result: Schema.Struct({ gitOperation: Schema.optional(Schema.Struct({ commit: Schema.optional(Schema.Struct({ sha: Schema.String })) })) }) }),
]);
const decodeToolAnswer = Schema.decodeUnknownOption(ToolAnswer);

// --- [SERVICES] ------------------------------------------------------------------------

class Ledger extends Context.Service<Ledger>()('@rasm/claude-harness/session/ledger', {
    make: Effect.gen(function* () {
        const uses = yield* SubscriptionRef.make(HashMap.empty<string, Use>());
        return {
            uses,
            track: Effect.fnUntraced(function* <E, R>(e: Frozen<ToolCallInput>, run: Effect.Effect<ToolCallResult, E, R>) {
                const [start, captured] = yield* Effect.all([DateTime.now, Ref.make(Option.none<ToolCallResult>())]);
                const command = e.tool === 'Bash' ? Option.some(e.command) : Option.none<string>();
                const use = new Use({ call: e.tool_use_id, agent: Option.fromUndefinedOr(e.agentId), tool: e.tool, command, start, end: Option.none(), commit: Option.none(), programs: [], changes: [] });
                yield* Effect.acquireRelease(
                    SubscriptionRef.modify(uses, (held) => (HashMap.has(held, use.call) ? [false, held] : [true, HashMap.set(held, use.call, use)])),
                    (owned) =>
                        owned
                            ? Effect.gen(function* () {
                                  const [end, answer, bash, shell] = yield* Effect.all([DateTime.now, Ref.get(captured), Effect.serviceOption(Bash), Effect.serviceOption(Shell)]);
                                  const ran = Option.filter(answer, ({ deny }) => deny === undefined);
                                  const parsed: Facts = yield* Option.match(Option.all({ text: command, ran, bash, shell }), {
                                      onNone: () => Effect.succeed({}),
                                      onSome: Effect.fnUntraced(
                                          function* (reached) {
                                              const { environment } = yield* reached.bash.shell(use.agent);
                                              const script = yield* reached.shell.read(reached.text, yield* environment);
                                              const invocations = (yield* script.invocations).flatMap(Struct.get('leaves'));
                                              return {
                                                  programs: Array.filterMap(invocations, (invocation) =>
                                                      invocation.name.pipe(
                                                          Option.map((program) => ({ program, path: invocation.path, operands: Array.filterMap(invocation.arguments.operands, ({ word }) => Result.fromOption(word.text, Function.constVoid)), cwd: invocation.cwd })),
                                                          Result.fromOption(Function.constVoid),
                                                      ),
                                                  ),
                                                  changes: invocations.flatMap((invocation) => [
                                                      ...Array.filterMap(invocation.writes, ({ text }) => Result.fromOption(text, Function.constVoid)).map((written) => ({ path: written, removed: false })),
                                                      ...Array.filterMap(invocation.arguments.effects.deletes, ({ text }) => Result.fromOption(text, Function.constVoid)).map((deleted) => ({ path: deleted, removed: true })),
                                                  ]),
                                              };
                                          },
                                          Effect.catchCause((cause) => Effect.as(Effect.logWarning('command unread', cause), {})),
                                      ),
                                  });
                                  const reported: Facts = ran.pipe(
                                      Option.filter(({ isError }) => isError !== true),
                                      Option.flatMap((result) => decodeToolAnswer({ ...result, tool: use.tool })),
                                      Option.match({
                                          onNone: () => ({}),
                                          onSome: (decoded) =>
                                              Match.value(decoded).pipe(
                                                  Match.discriminator('tool')('Write', 'Edit', ({ result: { filePath, staged } }) => (staged === true ? {} : { changes: [{ path: filePath, removed: false }] })),
                                                  Match.discriminator('tool')('NotebookEdit', ({ result: { notebook_path, error } }) => (error === undefined ? { changes: [{ path: notebook_path, removed: false }] } : {})),
                                                  Match.discriminator('tool')('Bash', ({ result: { gitOperation } }) => ({ commit: Option.fromUndefinedOr(gitOperation?.commit?.sha) })),
                                                  Match.exhaustive,
                                              ),
                                      }),
                                  );
                                  yield* SubscriptionRef.update(
                                      uses,
                                      HashMap.modify(use.call, (was) => new Use({ ...was, ...parsed, ...reported, end: Option.some(end), changes: [...(reported.changes ?? []), ...(parsed.changes ?? [])] })),
                                  );
                              })
                            : Effect.void,
                );
                return yield* Effect.tap(run, (result) => Ref.set(captured, Option.some(result)));
            }, Effect.scoped),
        };
    }),
}) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const ledgerLayer = Layer.effect(Ledger, Ledger.make);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ledger, ledgerLayer };
