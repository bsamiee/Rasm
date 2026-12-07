import { Action } from '@rasm/agent-policy/action';
import { Policy } from '@rasm/agent-policy/policy';
import { Report } from '@rasm/agent-report';
import { Shell } from '@rasm/shell/shell';
import type { Frozen, ToolCallInput, ToolCallResult } from 'claude-code';
import { Cause, Effect, Function, HashMap, Match, Option, Path, Predicate, Record, Schema, SchemaGetter, Struct, SubscriptionRef } from 'effect';
import { Engine } from '#/engine';
import type { Hooks } from '#/host/hooks';
import type { Mod } from '#/mod';
import { Bash } from '#/session/bash';
import { Ledger } from '#/session/ledger';

// --- [TYPES] ---------------------------------------------------------------------------

type ShellAction = Extract<Action, { readonly _tag: 'Shell' }>;
type Finding = Effect.Success<ReturnType<Policy['decide']>>['notes'][number];
type Proceed = Hooks<'tool.call'>['Proceed'];

// --- [CONSTANTS] -----------------------------------------------------------------------

const BUDGET_RESERVE_MS = 500;
const ALLOW = Policy.Decision.Allow({ notes: [], faults: [] });

// --- [MODELS] --------------------------------------------------------------------------

const CALLER_FIELDS = { tool_use_id: Schema.String, agentId: Schema.optional(Schema.String) };
const decodeCall = <const Fields extends Schema.Struct.Fields>(fields: Fields) => {
    const from = Schema.StructWithRest(Schema.Struct({ ...CALLER_FIELDS, ...fields }), [Action.cases.Mcp.fields.input]);
    return (fold: (input: typeof from.Type, by: Pick<Action, 'agent' | 'call'>) => Action) =>
        from.pipe(
            Schema.decodeTo(Schema.toType(Action), {
                decode: SchemaGetter.transform((input) => fold(input, { call: input.tool_use_id, agent: Option.fromUndefinedOr(input.agentId) })),
                encode: SchemaGetter.forbiddenEncoding,
            }),
        );
};
const ToolCall = Schema.Union([
    decodeCall({ tool: Schema.Literal('Bash'), command: Schema.String, run_in_background: Schema.optional(Schema.Literals([true, false, 'true', 'false'])) })(({ command, run_in_background: flag }, by) => Action.cases.Shell.make({ ...by, command, run: flag === true || flag === 'true' ? 'background' : 'foreground' })),
    decodeCall({ tool: Schema.Literal('Monitor'), command: Schema.String })(({ command }, by) => Action.cases.Shell.make({ ...by, command, run: 'monitored' })),
    decodeCall({ tool: Schema.Literal('Monitor'), ws: Schema.Struct({ url: Schema.String }) })(({ ws: { url } }, by) => Action.cases.Fetch.make({ ...by, url })),
    decodeCall({ tool: Schema.Literal('Read'), file_path: Schema.String })(({ file_path: path }, by) => Action.cases.Read.make({ ...by, path })),
    decodeCall({ tool: Schema.Literal('Write'), file_path: Schema.String, content: Schema.String })(({ file_path: path, content }, by) => Action.cases.Write.make({ ...by, path, content })),
    decodeCall({ tool: Schema.Literal('Edit'), file_path: Schema.String, old_string: Schema.String, new_string: Schema.String })(({ file_path: path, old_string, new_string }, by) => Action.cases.Edit.make({ ...by, path, old: old_string, new: new_string })),
    decodeCall({ tool: Schema.Literal('WebFetch'), url: Schema.String })(({ url }, by) => Action.cases.Fetch.make({ ...by, url })),
    decodeCall({ tool: Schema.Literal('Agent'), prompt: Schema.String, model: Schema.optional(Schema.String) })(({ prompt, model }, by) => Action.cases.Spawn.make({ ...by, prompt, model: Option.fromUndefinedOr(model) })),
    decodeCall({ tool: Schema.TemplateLiteralParser(['mcp__', Schema.String.check(Schema.isPattern(/^(?:(?!__)[^])+$/u)), '__', Schema.NonEmptyString]) })(({ tool: [, server, , tool], ...input }, by) =>
        Action.cases.Mcp.make({ ...by, server, tool, input: Struct.omit(input, [...Struct.keys(CALLER_FIELDS), 'consent', 'requestMeta']) }),
    ),
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatFinding = ({ subject, reason, values, next }: Finding): Report['rows'][number] => ({
    head: [subject],
    value: reason,
    facts: Record.collect(values, (label, value) => `${label} ${value}`),
    ...Option.match(next, { onNone: () => ({}), onSome: (call) => ({ call }) }),
});
const attachNotes = (result: ToolCallResult, notes: readonly Finding[]): ToolCallResult => (result.deny !== undefined || notes.length === 0 ? result : { ...result, context: [...(result.context ?? []), ...notes.map((finding) => new Report({ rows: [formatFinding(finding)] }).render())] });
const waitForBudget = (remaining: () => number) =>
    Effect.whileLoop({
        while: () => remaining() > BUDGET_RESERVE_MS,
        body: () => Effect.sleep(Math.max(1, remaining() - BUDGET_RESERVE_MS)),
        step: Function.constVoid,
    }).pipe(Effect.andThen(new Cause.TimeoutError('hook budget spent')));
const decide = (policy: Policy, action: Action, remaining: () => number) =>
    Match.value({ applies: policy.appliesTo(action._tag), spent: remaining() <= BUDGET_RESERVE_MS }).pipe(
        Match.when({ applies: false }, () => Effect.succeed(ALLOW)),
        Match.when({ spent: true }, () => Effect.as(Effect.logWarning('hook budget spent').pipe(Effect.annotateLogs({ action: action._tag, call: action.call })), ALLOW)),
        Match.orElse(() =>
            Bash.use((bash) => bash.shell(action.agent)).pipe(
                Effect.flatMap(({ environment, path }) => Effect.provideService(policy.decide(action, environment), Path.Path, path)),
                Effect.tap(({ faults }) => Effect.forEach(faults, (fault) => Effect.logWarning('policy fault').pipe(Effect.annotateLogs({ fault })), { discard: true })),
                Effect.raceFirst(waitForBudget(remaining)),
                Effect.catchCause((cause) => Effect.as(Effect.logWarning('judge failed', cause), ALLOW)),
                Effect.annotateLogs({ action: action._tag, call: action.call }),
            ),
        ),
    );
const inspectText = (policy: Policy, e: Frozen<ToolCallInput>, remaining: () => number, text: string | undefined, readOnly: boolean, result: ToolCallResult) =>
    result.deny !== undefined || text === undefined ? Effect.succeed(result) : Effect.map(decide(policy, Action.cases.Output.make({ call: e.tool_use_id, agent: Option.fromUndefinedOr(e.agentId), tool: e.tool, text, readOnly }), remaining), ({ notes }) => attachNotes(result, notes));
const monitor = Effect.fnUntraced(function* (policy: Policy, e: Frozen<ToolCallInput>, remaining: () => number, command: string) {
    const description = Predicate.isString(e['description']) && e['description'] !== '' ? e['description'] : command;
    const timeout = Predicate.isNumber(e['timeout']) && Number.isFinite(e['timeout']) && e['timeout'] > 0 ? { timeout_ms: e['timeout'] } : {};
    const called = yield* Engine.use((engine) => engine.callTool({ tool: 'Monitor', input: { command, description, ...timeout }, ...Struct.pick(e, ['agentId']) }));
    return yield* Match.value(called).pipe(
        Match.when({ deny: Match.string }, (denied) => Effect.succeed<ToolCallResult>(denied)),
        Match.when({ isError: true }, ({ text }) => Effect.succeed<ToolCallResult>({ deny: text ?? 'Monitor failed' })),
        Match.orElse(({ text, context, isReadOnly }) => inspectText(policy, e, remaining, text, isReadOnly === true, { result: { stdout: text ?? '', stderr: '', interrupted: false }, ...(context === undefined ? {} : { context }) })),
    );
});
const dispatchRewrite = (policy: Policy, e: Frozen<ToolCallInput>, next: Proceed, remaining: () => number, from: Action, to: Action) =>
    Match.value({ from, to }).pipe(
        Match.when({ from: { _tag: 'Shell', run: 'foreground' }, to: { _tag: 'Shell', run: 'background' } }, ({ to: { command } }) => {
            const { timeout: _timeout, ...untimed } = e;
            return next({ ...untimed, command, run_in_background: true });
        }),
        Match.when({ from: { _tag: 'Shell', run: Match.is('foreground', 'background') }, to: { _tag: 'Shell', run: 'monitored' } }, ({ to: { command } }) => monitor(policy, e, remaining, command)),
        Match.when({ to: { _tag: 'Shell' } }, ({ to: { command } }) => next({ ...e, command })),
        Match.orElse(() => next(e)),
    );
const judge = Effect.fnUntraced(function* (policy: Policy, e: Frozen<ToolCallInput>, next: Proceed, remaining: () => number, action: Action) {
    const [ledger, decision] = yield* Effect.all([Ledger, decide(policy, action, remaining)]);
    const result: ToolCallResult = yield* Match.valueTags(decision, {
        Deny: ({ reasons, notes }) => Effect.succeed<ToolCallResult>({ deny: new Report({ rows: [{ head: ['call refused'], facts: ['none of it ran'] }, ...reasons.map(formatFinding), ...notes.map(formatFinding)] }).render() }),
        Allow: () => next(e),
        Rewrite: ({ action: restated, rules }) => Effect.andThen(ledger.amend(action.call, { ran: Option.map(Option.liftPredicate(restated, Action.guards.Shell), Struct.pick(['command', 'run'])), rules }), dispatchRewrite(policy, e, next, remaining, action, restated)),
    });
    return attachNotes(result, decision.notes);
});
const traceShell = (action: ShellAction, remaining: () => number) =>
    remaining() <= BUDGET_RESERVE_MS
        ? Effect.void
        : Effect.gen(function* () {
              const [ledger, bash, shell] = yield* Effect.all([Ledger, Bash, Shell]);
              yield* SubscriptionRef.get(ledger.uses).pipe(
                  Effect.map(HashMap.get(action.call)),
                  Effect.flatMap(
                      Option.match({
                          onNone: () => Effect.void,
                          onSome: Effect.fnUntraced(function* (entry) {
                              const { environment, path } = yield* bash.shell(action.agent);
                              const { dialect, cwd } = yield* environment;
                              const script = yield* shell.read(Option.match(entry.ran, { onNone: () => action.command, onSome: Struct.get('command') }), { dialect, cwd });
                              const invocations = yield* Effect.provideService(script.invocations, Path.Path, path);
                              yield* ledger.amend(action.call, { invocations: invocations.flatMap(Struct.get('leaves')) });
                          }),
                      }),
                  ),
              );
          }).pipe(
              Effect.raceFirst(waitForBudget(remaining)),
              Effect.catchCause((cause) => Effect.logWarning('command parse failed', cause).pipe(Effect.annotateLogs({ call: action.call }))),
          );
const enforceCall = Effect.fnUntraced(function* (policy: Policy, called: Frozen<ToolCallInput>, proceed: Proceed) {
    const remaining = () => proceed.budget.remainingMs;
    const action = Schema.decodeUnknownOption(ToolCall)(called);
    const shell = Option.filter(action, Action.guards.Shell);
    const ran = Option.match(action, { onNone: () => proceed(called), onSome: (decoded) => judge(policy, called, proceed, remaining, decoded) }).pipe(Effect.flatMap((answered) => inspectText(policy, called, remaining, answered.text, answered.isReadOnly === true, answered)));
    const result = yield* Ledger.use((ledger) => ledger.track(called, Option.map(shell, Struct.pick(['command', 'run'])), ran));
    yield* result.deny === undefined ? Option.match(shell, { onNone: () => Effect.void, onSome: (shellAction) => traceShell(shellAction, remaining) }) : Effect.void;
    return result;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

function enforce(policy: Policy): Mod<Bash | Shell> {
    return {
        layer: Bash.layer,
        hooks: {
            'session.end': (ended, proceed) => Effect.andThen(policy.clear(), proceed(ended)),
            'session.compact': (compacted, proceed) => Effect.tap(proceed(compacted), ({ messages }) => (messages !== undefined && compacted.trigger !== 'precompute' ? policy.forget(Option.fromUndefinedOr(compacted.agentId)) : Effect.void)),
            'tool.call': (called, proceed) => enforceCall(policy, called, proceed),
        },
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { enforce };
