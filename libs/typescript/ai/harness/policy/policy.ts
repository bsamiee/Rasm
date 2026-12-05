import type { Report } from '@rasm/agent-report';
import type { Editor } from '@rasm/shell/edit';
import type { Invocation } from '@rasm/shell/invocation';
import type { Script } from '@rasm/shell/script';
import { Shell } from '@rasm/shell/shell';
import { Array, Cause, Combiner, ConfigProvider, Data, Effect, Equal, Exit, type FileSystem, Filter, HashSet, Match, Number, Option, Order, Ordering, Path, Predicate, Record, Reducer, Ref, Result, Stream, Struct } from 'effect';
import type { ChildProcessSpawner } from 'effect/process';
import { Action } from '#/action';

// --- [TYPES] ---------------------------------------------------------------------------

type NonShell = Exclude<Action['_tag'], 'Shell'>;
type RunMode = (typeof Action.cases.Shell.Type)['run'];
type Requirements = Shell | FileSystem.FileSystem | Path.Path | ChildProcessSpawner.ChildProcessSpawner;
type RuleOutput<V> = readonly V[] | Effect.Effect<readonly V[], Cause.YieldableError, Requirements>;
interface Finding {
    readonly rules: Array.NonEmptyReadonlyArray<string>;
    readonly subject: string;
    readonly reason: string;
    readonly values: Readonly<Record<string, string>>;
    readonly next: Option.Option<NonNullable<Report['next']>>;
}
interface DecisionMeta {
    readonly notes: readonly Finding[];
    readonly faults: readonly string[];
}
type Decision = Data.TaggedEnum<{
    Allow: DecisionMeta;
    Deny: DecisionMeta & { readonly reasons: Array.NonEmptyReadonlyArray<Finding> };
    Rewrite: DecisionMeta & { readonly action: Action; readonly rules: readonly string[] };
}>;
type NoticeFields = Pick<Finding, 'subject' | 'reason'> & {
    readonly values?: Finding['values'];
    readonly next?: Option.Option.Value<Finding['next']>;
};
type Verdict = Data.TaggedEnum<{
    Deny: NoticeFields;
    Note: NoticeFields & { readonly once: 'session' | 'agent' | 'call' };
    Edit: { readonly apply: Parameters<Shell['Service']['edit']>[1] };
    Run: NoticeFields & { readonly mode: RunMode };
    Drop: { readonly flags: readonly string[] };
    Rename: { readonly flags: Readonly<Record<string, string>> };
    Ensure: { readonly flags: Array.NonEmptyReadonlyArray<string>; readonly unless?: readonly string[] };
}>;
type ShellVerdict = Extract<Verdict, { readonly _tag: 'Deny' | 'Note' | 'Edit' | 'Run' }>;
type ActionVerdict<K extends NonShell> = K extends 'Output' ? Extract<Verdict, { readonly _tag: 'Note' }> : Extract<Verdict, { readonly _tag: 'Deny' | 'Note' }>;
interface ScopedNote {
    readonly finding: Finding;
    readonly once: Extract<Verdict, { readonly _tag: 'Note' }>['once'];
}
interface RunTransition {
    readonly mode: RunMode;
    readonly notes: readonly ScopedNote[];
}
interface ShellCall {
    readonly action: typeof Action.cases.Shell.Type;
    readonly script: Script;
    readonly invocations: readonly Invocation[];
    readonly cwd: string;
    readonly shell: Shell['Service'];
    readonly path: Path.Path;
    readonly run: RunMode;
}
interface StaticDenial extends Omit<NoticeFields, 'reason'> {
    readonly deny: string;
    readonly decide?: never;
}
interface StaticProgramDenial extends Omit<NoticeFields, 'subject' | 'reason'> {
    readonly deny: string;
    readonly when?: readonly string[];
    readonly unless?: readonly string[];
    readonly drop?: never;
    readonly rename?: never;
    readonly ensure?: never;
    readonly decide?: never;
}
type StaticFlagRule =
    | { readonly drop: readonly string[]; readonly rename?: never; readonly ensure?: never; readonly deny?: never; readonly decide?: never }
    | { readonly rename: Readonly<Record<string, string>>; readonly drop?: never; readonly ensure?: never; readonly deny?: never; readonly decide?: never }
    | { readonly ensure: Array.NonEmptyReadonlyArray<string>; readonly unless?: readonly string[]; readonly drop?: never; readonly rename?: never; readonly deny?: never; readonly decide?: never };
type ProgramRule = { readonly program: string; readonly aliases?: readonly string[]; readonly path?: readonly (string | Array.NonEmptyReadonlyArray<string>)[]; readonly action?: never } & (
    | StaticProgramDenial
    | StaticFlagRule
    | { readonly decide: (invocation: Invocation, call: ShellCall) => RuleOutput<Verdict>; readonly deny?: never; readonly drop?: never; readonly rename?: never; readonly ensure?: never }
);
type ScriptRule = { readonly action: 'Shell'; readonly program?: never } & (StaticDenial | { readonly decide: (script: Script, call: ShellCall) => RuleOutput<ShellVerdict>; readonly deny?: never });
type ActionRule<K extends NonShell> = { readonly action: K; readonly program?: never } & ((Extract<Verdict, { readonly _tag: 'Deny' }> extends ActionVerdict<K> ? StaticDenial : never) | { decide(action: (typeof Action.cases)[K]['Type']): RuleOutput<ActionVerdict<K>>; readonly deny?: never });
type RuleTable = Readonly<Record<string, ProgramRule | ScriptRule | { [K in NonShell]: ActionRule<K> }[NonShell] | null>>;
type Collected = typeof Collected.initialValue;
type Scope = Data.TaggedEnum<{ Session: object; Agent: Pick<Action, 'agent'> }>;
interface NoteKey {
    readonly content: Omit<Finding, 'rules'>;
    readonly scope: Scope;
}
type ShellEvaluator = (call: ShellCall) => Effect.Effect<Collected, never, Requirements>;
type ActionEvaluator = (action: Action) => Effect.Effect<Collected, never, Requirements>;
interface CompiledRules {
    readonly shell: readonly ShellEvaluator[];
    readonly actions: ReadonlyMap<NonShell, readonly ActionEvaluator[]>;
}
type Environment = Required<Pick<Parameters<Shell['Service']['read']>[1], 'cwd' | 'dialect'>>;
interface ShellOutcome extends Pick<Collected, 'faults' | 'run' | 'notes' | 'reasons'> {
    readonly script: Script;
    readonly rules: readonly string[];
}
interface RewriteProgress extends Pick<Collected, 'faults' | 'run' | 'notes'> {
    readonly trail: Array.NonEmptyReadonlyArray<{ readonly script: Script; readonly by: readonly string[] }>;
    readonly initial: Option.Option<Pick<Collected, 'run' | 'notes'>>;
}
interface EditState extends Pick<Collected, 'edits' | 'faults'> {
    readonly script: Option.Option<Script>;
    readonly failed: readonly string[];
}
interface DecisionOutcome extends Pick<Collected, 'faults' | 'notes' | 'reasons'> {
    readonly rewritten: Option.Option<Action>;
    readonly rules: readonly string[];
}
interface FlagNode {
    readonly bound: Invocation['flags'][number];
    readonly word: Option.Option.Value<Invocation['flags'][number]['spelled']['node']>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const byRunMode = Order.mapInput(Number.Order, ({ mode }: RunTransition) => Action.cases.Shell.fields.run.literals.indexOf(mode));
const Collected = Struct.makeReducer({
    reasons: Array.getReadonlyReducerConcat<Finding>(),
    notes: Array.getReadonlyReducerConcat<ScopedNote>(),
    faults: Array.getReadonlyReducerConcat<string>(),
    edits: Array.getReadonlyReducerConcat<{ readonly rule: string; readonly apply: Extract<Verdict, { readonly _tag: 'Edit' }>['apply'] }>(),
    run: Reducer.make<RunTransition>((self, that) => Ordering.match(byRunMode(self, that), { onLessThan: () => that, onEqual: () => ({ ...self, notes: [...self.notes, ...that.notes] }), onGreaterThan: () => self }), { mode: 'foreground', notes: [] }),
    drop: Array.getReadonlyReducerConcat<string>(),
    rename: Record.makeReducerUnion<string, string>(Combiner.last()),
    ensure: Array.getReadonlyReducerConcat<Extract<Verdict, { readonly _tag: 'Ensure' }>>(),
});

// --- [MODELS] --------------------------------------------------------------------------

const Scope = Data.taggedEnum<Scope>();

// --- [SERVICES] ------------------------------------------------------------------------

class Policy {
    static readonly Decision = Data.taggedEnum<Decision>();
    static readonly Verdict = Data.taggedEnum<Verdict>();

    readonly #rules: RuleTable;
    readonly #notified = Ref.makeUnsafe(HashSet.empty<NoteKey>());
    #compiled: CompiledRules | undefined;

    constructor(...inputs: readonly (RuleTable | Policy)[]) {
        const tables = inputs.map((input) => (input instanceof Policy ? input.#rules : input));
        this.#rules = Record.makeReducerUnion<string, RuleTable[string]>(Combiner.last()).combineAll(tables);
    }

    appliesTo(kind: Action['_tag']): boolean {
        const compiled = this.#getCompiled();
        return kind === 'Shell' ? compiled.shell.length > 0 : compiled.actions.has(kind);
    }

    forget(agent: Action['agent']) {
        return Ref.update(
            this.#notified,
            HashSet.filter(({ scope }) => !Equal.equals(scope, Scope.Agent({ agent }))),
        );
    }

    clear() {
        return Ref.set(this.#notified, HashSet.empty());
    }

    decide<E, R>(action: Action, environment: Effect.Effect<Environment, E, R>) {
        return Effect.gen({ self: this }, function* () {
            const compiled = this.#getCompiled();
            const outcome = yield* Action.matchOrElse(action, { Shell: (shellAction) => decideShell(shellAction, compiled.shell, environment) }, (other) => evaluateAction(other, compiled.actions.get(other._tag) ?? []));
            const fresh = yield* this.#recordNotes(action.agent, outcome.notes);
            const meta: DecisionMeta = { notes: fresh, faults: Array.dedupe(outcome.faults) };
            const reasons = Array.dedupe(outcome.reasons);
            if (Array.isReadonlyArrayNonEmpty(reasons)) {
                return Policy.Decision.Deny({ ...meta, reasons });
            }
            return Option.match(outcome.rewritten, {
                onNone: () => Policy.Decision.Allow(meta),
                onSome: (rewrittenAction) => Policy.Decision.Rewrite({ ...meta, action: rewrittenAction, rules: outcome.rules }),
            });
        });
    }

    #getCompiled(): CompiledRules {
        this.#compiled ??= compileTable(this.#rules);
        return this.#compiled;
    }

    #recordNotes(agent: Action['agent'], notes: Collected['notes']) {
        if (Array.isReadonlyArrayEmpty(notes)) {
            return Effect.succeed(Array.empty<Finding>());
        }
        const keyed = Array.dedupeWith(
            notes.map(({ finding, once }) => {
                const content = Struct.omit(finding, ['rules']);
                return { finding, content, key: Option.map(scopeOf[once](agent), (scope): NoteKey => ({ content, scope })) };
            }),
            (left, right) => Equal.equals(left.content, right.content),
        );
        return Ref.modify(this.#notified, (seen) => {
            const fresh = keyed.filter(({ key }) => !Option.exists(key, hasKey(seen)));
            const remembered = Array.getSomes(fresh.map(Struct.get('key')));
            return [fresh.map(Struct.get('finding')), HashSet.union(seen, HashSet.fromIterable(remembered))] as const;
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const scopeOf: Readonly<Record<ScopedNote['once'], (agent: Action['agent']) => Option.Option<Scope>>> = {
    session: () => Option.some(Scope.Session()),
    agent: (agent) => Option.some(Scope.Agent({ agent })),
    call: () => Option.none(),
};
const hasKey = (seen: HashSet.HashSet<NoteKey>) => (key: NoteKey) => HashSet.has(seen, key);
const makeFinding = (rules: Array.NonEmptyReadonlyArray<string>, { subject, reason, values = {}, next }: { readonly subject: string; readonly reason: string; readonly values?: Finding['values'] | undefined; readonly next?: Option.Option.Value<Finding['next']> | undefined }): Finding => ({
    rules,
    subject,
    reason,
    values,
    next: Option.fromUndefinedOr(next),
});
const isFromRules =
    (rules: readonly string[]) =>
    ({ finding }: ScopedNote): boolean =>
        finding.rules.some((rule) => rules.includes(rule));
const withdraw = (rules: readonly string[], transition: RunTransition, fallback: RunTransition): RunTransition => (Array.isReadonlyArrayNonEmpty(transition.notes) && transition.notes.every(isFromRules(rules)) ? fallback : { ...transition, notes: transition.notes.filter(Predicate.not(isFromRules(rules))) });
const formatCause = <E>(cause: Cause.Cause<E>) => Cause.prettyErrors(cause).map(Struct.get('message')).join('; ');
const liftVerdict = (rule: string): ((verdict: Verdict) => Collected) =>
    Policy.Verdict.$match({
        Deny: (fields) => ({ ...Collected.initialValue, reasons: [makeFinding([rule], fields)] }),
        Note: ({ once, ...fields }) => ({ ...Collected.initialValue, notes: [{ finding: makeFinding([rule], fields), once }] }),
        Edit: ({ apply }) => ({ ...Collected.initialValue, edits: [{ rule, apply }] }),
        Run: ({ mode, ...fields }) => ({ ...Collected.initialValue, run: { mode, notes: [{ finding: makeFinding([rule], fields), once: 'call' as const }] } }),
        Drop: ({ flags }) => ({ ...Collected.initialValue, drop: flags }),
        Rename: ({ flags }) => ({ ...Collected.initialValue, rename: flags }),
        Ensure: (ensure) => ({ ...Collected.initialValue, ensure: [ensure] }),
    });
const evaluate = (rule: string) => {
    const lift = liftVerdict(rule);
    return (verdicts: () => RuleOutput<Verdict>): Effect.Effect<Collected, never, Requirements> =>
        Effect.suspend(() => {
            const given = verdicts();
            return Effect.isEffect(given) ? given : Effect.succeed(given);
        }).pipe(
            Effect.map((given) => Collected.combineAll(given.map(lift))),
            Effect.catchCause((cause) => Effect.succeed({ ...Collected.initialValue, faults: [`${rule}: no verdict, ${formatCause(cause)}`] })),
        );
};
const rewriteFlag =
    (drop: readonly string[], renames: readonly (readonly [string, string])[]) =>
    ({ bound }: FlagNode) => {
        const renamed = Array.findFirst(renames, ([from, target]) => (bound.spells(from) && target !== bound.spelling ? Option.some(target) : Option.none()));
        const name = Option.getOrElse(renamed, () => bound.spelling);
        const inlineValue = Option.toArray(Array.findFirst(bound.values, ({ node, text }) => (Option.isNone(node) ? text : Option.none())));
        const dropped = bound.spells(...drop);
        const short = !bound.spelling.startsWith('--') && !name.startsWith('--');
        const long = name.startsWith('--');
        const base = { changed: Option.isSome(renamed), dropped, name, letters: '', words: Array.empty<string>(), gone: Array.empty<FlagNode['word']>() };
        return Match.value({ dropped, short, long }).pipe(
            Match.when({ dropped: true }, () => ({ ...base, changed: true, gone: Array.getSomes(bound.values.map(Struct.get('node'))) })),
            Match.when({ short: true }, () => ({ ...base, letters: [name.slice(1), ...inlineValue].join('') })),
            Match.when({ long: true }, () => ({ ...base, words: [[name, ...inlineValue].join('=')] })),
            Match.orElse(() => ({ ...base, words: [name, ...inlineValue] })),
        );
    };
const rewriteFlagGroup =
    (drop: readonly string[], renames: readonly (readonly [string, string])[]) =>
    (group: Array.NonEmptyReadonlyArray<FlagNode>): readonly ((editor: Editor) => ReturnType<Editor['replace']>)[] => {
        const { word, bound: first } = Array.headNonEmpty(group);
        const parts = Array.map(group, rewriteFlag(drop, renames));
        if (!parts.some(Struct.get('changed'))) {
            return [];
        }
        const firstPart = Array.headNonEmpty(parts);
        if (Option.isSome(first.spelled.text) || firstPart.dropped) {
            const letters = parts.map(Struct.get('letters')).join('');
            const target = Option.match(Array.last(parts.flatMap(Struct.get('gone'))), { onNone: () => word, onSome: (value) => [word, value] as const });
            const replacement = [...parts.flatMap(Struct.get('words')), ...(letters === '' ? [] : [`-${letters}`])];
            return [(editor: Editor) => (Array.isReadonlyArrayNonEmpty(replacement) ? editor.replace(target, replacement) : editor.remove(target))];
        }
        const prefix = Option.filter(Array.head(word.parts), (part) => part.type === 'Lit' && part.value === `${first.spelling}=`);
        return Option.toArray(Option.map(prefix, (part) => (editor: Editor) => editor.replace(part, [firstPart.name.startsWith('--') ? `${firstPart.name}=` : firstPart.name])));
    };
const applyFlagVerdicts = (rule: string, invocation: Invocation, insertAfter: Option.Option<NonNullable<Parameters<Editor['after']>[0]>>, collected: Collected): Collected => {
    if (Array.isReadonlyArrayEmpty(collected.drop) && Record.isEmptyRecord(collected.rename) && Array.isReadonlyArrayEmpty(collected.ensure)) {
        return collected;
    }
    const renames = Record.toEntries(collected.rename);
    const placed = Array.filterMap(
        invocation.flags,
        Filter.fromPredicateOption((bound) => Option.map(bound.spelled.node, (word): FlagNode => ({ bound, word }))),
    );
    const groups = Array.isReadonlyArrayNonEmpty(placed) ? Array.groupWith(placed, (left, right) => left.word === right.word) : [];
    const flagRewrites = groups.flatMap(rewriteFlagGroup(collected.drop, renames));
    const ensuredEdits = collected.ensure.filter(({ flags, unless = [] }) => !invocation.has(Array.headNonEmpty(flags), ...unless)).flatMap(({ flags }) => Option.toArray(insertAfter).map((word) => (editor: Editor) => editor.after(word, flags)));
    const edits = [...flagRewrites, ...ensuredEdits];
    return { ...collected, drop: [], rename: {}, ensure: [], edits: [...collected.edits, ...(Array.isReadonlyArrayNonEmpty(edits) ? [{ rule, apply: (editor: Editor) => edits.map((apply) => apply(editor)) }] : [])] };
};
const liftStaticFlags = (rule: StaticFlagRule) =>
    Match.value(rule).pipe(
        Match.when({ drop: Match.defined }, ({ drop }) => Policy.Verdict.Drop({ flags: drop })),
        Match.when({ rename: Match.defined }, ({ rename }) => Policy.Verdict.Rename({ flags: rename })),
        Match.orElse(({ ensure, unless }) => Policy.Verdict.Ensure({ flags: ensure, ...(unless === undefined ? {} : { unless }) })),
    );
const compileProgram = (rule: string, { program, aliases = [], path = [], ...row }: ProgramRule): ShellEvaluator => {
    const names = new Set([program, ...aliases]);
    const collect = evaluate(rule);
    const select = (invocation: Invocation) => {
        const matchedPath = Array.take([...invocation.subcommands, ...invocation.operands.map(({ word }) => word).filter((word) => !invocation.rest.includes(word))], path.length);
        const running = Match.value(invocation.program).pipe(
            Match.tag('External', 'Builtin', ({ name }) => names.has(name)),
            Match.orElse(() => false),
        );
        const insertAfter = Option.flatMap(
            Option.orElse(Array.last(matchedPath), () => Array.head(invocation.words)),
            ({ node }) => node,
        );
        return Option.liftPredicate({ invocation, insertAfter, matchedPath }, () => running && matchedPath.length === path.length && Array.zip(path, matchedPath).every(([part, word]) => word.spells(...Array.ensure(part))));
    };
    const decide = Match.value(row).pipe(
        Match.when({ decide: Predicate.isFunction }, (given) => (invocation: Invocation, call: ShellCall, _matchedPath: Invocation['words']) => given.decide(invocation, call)),
        Match.when({ deny: Match.string }, ({ when = [], unless = [], deny, ...fields }) => (invocation: Invocation, _call: ShellCall, matchedPath: Invocation['words']) => {
            const own = invocation.flags.filter(({ depth }) => depth >= path.length);
            const flags = Array.dedupe(own.filter((bound) => bound.spells(...when)).flatMap(({ spelled }) => Option.toArray(spelled.text)));
            const matches = (Array.isReadonlyArrayEmpty(when) || own.some((bound) => bound.spells(...when))) && !own.some((bound) => bound.spells(...unless));
            return matches ? [Policy.Verdict.Deny({ ...fields, subject: [...Option.toArray(invocation.name), ...Array.getSomes(matchedPath.map(({ text }) => text)), ...flags].join(' '), reason: deny })] : [];
        }),
        Match.orElse((flagRule) => {
            const verdict = liftStaticFlags(flagRule);
            return () => [verdict];
        }),
    );
    return (call) =>
        Effect.forEach(Array.filterMap(call.invocations, Filter.fromPredicateOption(select)), ({ invocation, insertAfter, matchedPath }) =>
            Effect.map(
                collect(() => decide(invocation, call, matchedPath)),
                (collected) => applyFlagVerdicts(rule, invocation, insertAfter, collected),
            ),
        ).pipe(Effect.map(Collected.combineAll));
};
const compileScript = (rule: string, row: ScriptRule): ShellEvaluator => {
    if (row.decide !== undefined) {
        const collect = evaluate(rule);
        return (call) => collect(() => row.decide(call.script, call));
    }
    const denied = Effect.succeed({ ...Collected.initialValue, reasons: [makeFinding([rule], { subject: row.subject, reason: row.deny, values: row.values, next: row.next })] });
    return () => denied;
};
const compileAction = <K extends NonShell>(rule: string, row: ActionRule<K>): ActionEvaluator => {
    if (row.decide !== undefined) {
        const collect = evaluate(rule);
        const matches = Action.guards[row.action];
        return (action) => (matches(action) ? collect(() => row.decide(action)) : Effect.succeed(Collected.initialValue));
    }
    const denied = Effect.succeed({ ...Collected.initialValue, reasons: [makeFinding([rule], { subject: row.subject, reason: row.deny, values: row.values, next: row.next })] });
    return () => denied;
};
const compileTable = (rules: RuleTable): CompiledRules => {
    const [shell, nonShell] = Array.partition(Record.toEntries(Record.filter(rules, Predicate.isNotNull)), ([rule, row]) => {
        if (row.program !== undefined) {
            return Result.succeed(compileProgram(rule, row));
        }
        if (row.action === 'Shell') {
            return Result.succeed(compileScript(rule, row));
        }
        return Result.fail([row.action, compileAction(rule, row)] as const);
    });
    const actions = new Map(
        Map.groupBy(nonShell, ([kind]) => kind)
            .entries()
            .map(([kind, group]) => [kind, group.map(([, evaluator]) => evaluator)] as const),
    );
    return { shell, actions };
};
const evaluateAction = (action: Action, evaluators: readonly ActionEvaluator[]) =>
    Effect.map(
        Effect.forEach(evaluators, (evaluator) => evaluator(action)),
        (sums): DecisionOutcome => ({ ...Collected.combineAll(sums), rules: [], rewritten: Option.none() }),
    );
const attemptEdits = (shell: Shell['Service'], script: Script, edits: EditState['edits']) => Effect.exit(shell.edit(script, (editor, within) => edits.flatMap(({ apply }) => apply(editor, within))));
const applyEdit = (shell: Shell['Service'], script: Script) =>
    Effect.fnUntraced(function* (held: EditState, edit: EditState['edits'][number]) {
        const joined = yield* attemptEdits(shell, script, [...held.edits, edit]);
        const alone = Exit.isFailure(joined) && Array.isReadonlyArrayNonEmpty(held.edits) ? yield* attemptEdits(shell, script, [edit]) : joined;
        return Match.value({ joined, alone, idle: Option.exists(held.script, ({ source }) => source === script.source) }).pipe(
            Match.when({ joined: Exit.isSuccess }, ({ joined: { value } }): EditState => ({ ...held, edits: [...held.edits, edit], script: Option.some(value) })),
            Match.when({ alone: Exit.isSuccess, idle: true }, ({ alone: { value } }): EditState => ({ ...held, edits: [edit], script: Option.some(value) })),
            Match.when({ alone: Exit.isFailure }, ({ alone: { cause } }): EditState => ({ ...held, failed: [...held.failed, edit.rule], faults: [...held.faults, `${edit.rule}: rewrite not applied, ${formatCause(cause)}`] })),
            Match.orElse(() => held),
        );
    });
const runShellRound = ({ action, evaluators, cwd, shell, path, initialRun, words }: { readonly action: ShellCall['action']; readonly evaluators: readonly ShellEvaluator[]; readonly cwd: string; readonly shell: Shell['Service']; readonly path: Path.Path; readonly initialRun: RunTransition; readonly words: number }) =>
    Effect.fnUntraced(function* ({ trail, run: reached, notes: accumulatedNotes, faults: accumulatedFaults, initial }: RewriteProgress): Effect.fn.Return<readonly [readonly ShellOutcome[], Option.Option<RewriteProgress>], Effect.Error<Script['invocations']>, Requirements> {
        const { script } = Array.lastNonEmpty(trail);
        const invocations = (yield* script.invocations).flatMap(({ leaves }) => leaves);
        const sum = Collected.combineAll(yield* Effect.forEach(evaluators, (evaluator) => evaluator({ action, script, invocations, cwd, shell, path, run: reached.mode })));
        const before = Array.dedupe(trail.flatMap((seen) => seen.by));
        if (Array.isReadonlyArrayNonEmpty(sum.reasons)) {
            const reasons: Array.NonEmptyReadonlyArray<Finding> = Array.isReadonlyArrayNonEmpty(before) ? [makeFinding(before, { subject: 'call', reason: 'refused after rewrite', values: { rewrite: script.source } }), ...sum.reasons] : sum.reasons;
            return [[{ run: Order.max(byRunMode)(reached, sum.run), notes: sum.notes, faults: [...accumulatedFaults, ...sum.faults], script, rules: [], reasons }], Option.none()] as const;
        }
        const edited = yield* Effect.reduce(sum.edits, (): EditState => ({ edits: [], script: Option.none(), faults: [], failed: [] }), applyEdit(shell, script));
        const by = edited.edits.map((each) => each.rule);
        const editors = Array.dedupe([...before, ...by]);
        const held = {
            run: Order.max(byRunMode)(reached, withdraw(edited.failed, sum.run, Collected.initialValue.run)),
            notes: [...accumulatedNotes, ...sum.notes.filter(Predicate.not(isFromRules(edited.failed)))],
            faults: [...accumulatedFaults, ...sum.faults, ...edited.faults],
        };
        const kept = Option.getOrElse(initial, () => ({ run: held.run, notes: held.notes }));
        const rewritten = Option.filter(edited.script, ({ source }) => source !== script.source);
        const sources = [...trail.map((seen) => seen.script.source), ...Option.toArray(rewritten).map(({ source }) => source)];
        const revert = (how: string) =>
            [[{ run: withdraw(editors, kept.run, initialRun), notes: kept.notes.filter(Predicate.not(isFromRules(editors))), script: Array.headNonEmpty(trail).script, reasons: [], rules: [], faults: [...held.faults, `${editors.join(', ')}: rewrites ${how}, call ran as written`] }], Option.none()] as const;
        return Match.value({ rewritten: Option.getOrUndefined(rewritten), cycled: new Set(sources).size < sources.length, endless: trail.length >= editors.length * Math.max(1, words) + 2, moved: held.run.mode !== reached.mode }).pipe(
            Match.when({ rewritten: Match.defined, cycled: true }, () => revert(`undo each other (${sources.join(' then ')})`)),
            Match.when({ rewritten: Match.defined, endless: true }, () => revert(`never converge (${trail.length} rounds, last ${sources.at(-1)})`)),
            Match.when({ rewritten: Match.defined }, ({ rewritten: next }) => [[], Option.some({ ...held, initial: Option.some(kept), trail: Array.append(trail, { script: next, by }) })] as const),
            Match.when({ moved: true }, () => [[], Option.some({ ...held, initial: Option.some(kept), trail })] as const),
            Match.orElse(() => [[{ ...held, script, rules: before, reasons: [] }], Option.none()] as const),
        );
    });
const decideShell = Effect.fnUntraced(function* <E, R>(action: ShellCall['action'], evaluators: readonly ShellEvaluator[], environment: Effect.Effect<Environment, E, R>) {
    const [shell, path, { dialect, cwd }] = yield* Effect.all([Shell, Path.Path, environment]);
    const initialScript = yield* shell.read(action.command, { dialect, cwd });
    const initialRun: RunTransition = { mode: action.run, notes: [] };
    const words = Number.sumAll((yield* initialScript.invocations).flatMap(({ leaves }) => leaves).map((invocation) => invocation.words.length));
    const round = runShellRound({ action, evaluators, cwd, shell, path, initialRun, words });
    const { script, run, notes, faults, reasons, rules } = yield* Stream.paginate({ trail: [{ script: initialScript, by: [] }], run: initialRun, notes: [], faults: [], initial: Option.none() }, round).pipe(
        Stream.runLast,
        Effect.map(Option.getOrElse((): ShellOutcome => ({ script: initialScript, run: initialRun, notes: [], faults: [], reasons: [], rules: [] }))),
        Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnvRecord({ ...dialect.environment })),
    );
    const rewrittenAction = Action.cases.Shell.make({ ...action, command: script.source, run: run.mode });
    return {
        reasons,
        faults,
        rules: Array.dedupe([...rules, ...run.notes.flatMap(({ finding }) => finding.rules)]),
        notes: [...notes, ...(Array.isReadonlyArrayNonEmpty(reasons) ? [] : run.notes)],
        rewritten: Option.liftPredicate(rewrittenAction, () => rewrittenAction.command !== action.command || rewrittenAction.run !== action.run),
    } satisfies DecisionOutcome;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Policy };
