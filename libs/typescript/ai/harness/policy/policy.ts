import type { Report } from '@rasm/agent-report';
import type { Editor } from '@rasm/shell/edit';
import type { Invocation } from '@rasm/shell/invocation';
import type { Script } from '@rasm/shell/script';
import { Shell } from '@rasm/shell/shell';
import { Array, Cause, Combiner, ConfigProvider, Data, Effect, Equal, Exit, type FileSystem, Filter, HashSet, Match, Number, Option, Order, Ordering, Path, Predicate, Record, Reducer, Ref, Stream, Struct } from 'effect';
import type { ChildProcessSpawner } from 'effect/process';
import { Action } from '#/action';

// --- [TYPES] ---------------------------------------------------------------------------

type Kind = Action['_tag'];
type NonShell = Exclude<Kind, 'Shell'>;
type Requirements = Shell | FileSystem.FileSystem | Path.Path | ChildProcessSpawner.ChildProcessSpawner;
type Verdicts<V> = readonly V[] | Effect.Effect<readonly V[], Cause.YieldableError, Requirements>;
interface Finding {
    readonly rules: Array.NonEmptyReadonlyArray<string>;
    readonly subject: string;
    readonly reason: string;
    readonly values: Readonly<Record<string, string>>;
    readonly next: Option.Option<NonNullable<Report['next']>>;
}
interface Reported {
    readonly notes: readonly Finding[];
    readonly faults: readonly string[];
}
type Decision = Data.TaggedEnum<{
    Allow: Reported;
    Deny: Reported & { readonly reasons: Array.NonEmptyReadonlyArray<Finding> };
    Rewrite: Reported & { readonly action: Action; readonly rules: readonly string[] };
}>;
type Said = Pick<Finding, 'subject'> & { readonly values?: Finding['values']; readonly next?: NonNullable<Report['next']> };
interface Denial extends Said {
    readonly deny: string;
}
interface Edit {
    readonly edit: (editor: Editor, within: (nested: Script) => Editor) => readonly ReturnType<Editor['replace']>[];
}
interface Note extends Said {
    readonly note: string;
    readonly once: 'session' | 'agent' | 'call';
}
interface Heard {
    readonly outcome: Finding;
    readonly once: Note['once'];
}
interface Move extends Pick<typeof Action.cases.Shell.Type, 'run'> {
    readonly notes: readonly Heard[];
}
interface Ensure {
    readonly ensure: Array.NonEmptyReadonlyArray<string>;
    readonly unless?: readonly string[];
}
type FlagEdit = Ensure | { readonly drop: readonly string[] } | { readonly rename: Readonly<Record<string, string>> };
interface Stated {
    readonly Shell: Denial | Edit | (Pick<Move, 'run'> & Omit<Note, 'once'>);
    readonly Output: never;
}
type Verdict<K extends Kind> = Note | (K extends keyof Stated ? Stated[K] : Denial);
interface Call extends Pick<Move, 'run'> {
    readonly action: typeof Action.cases.Shell.Type;
    readonly script: Script;
    readonly invocations: readonly Invocation[];
    readonly cwd: string;
    readonly shell: Shell['Service'];
    readonly path: Path.Path;
}
type ProgramRow = { readonly program: string; readonly aliases?: readonly string[]; readonly path?: readonly (string | Array.NonEmptyReadonlyArray<string>)[]; readonly action?: never } & (
    | (Omit<Denial, 'subject'> & { readonly when?: readonly string[]; readonly unless?: readonly string[] })
    | FlagEdit
    | { readonly decide: (invocation: Invocation, call: Call) => Verdicts<Verdict<'Shell'> | FlagEdit> }
);
type ScriptRow = { readonly action: 'Shell'; readonly program?: never } & (Denial | { readonly decide: (script: Script, call: Call) => Verdicts<Verdict<'Shell'>> });
type ActionRow<K extends NonShell> = { readonly action: K; readonly program?: never } & ((Denial extends Verdict<K> ? Denial : never) | { decide(action: (typeof Action.cases)[K]['Type']): Verdicts<Verdict<K>> });
type Table = Readonly<Record<string, ProgramRow | ScriptRow | { [K in NonShell]: ActionRow<K> }[NonShell] | null>>;
type Tally = typeof Tally.initialValue;
type Compiled = typeof Compiled.initialValue;
type Scope = Data.TaggedEnum<{ Session: object; Agent: Pick<Action, 'agent'>; Call: object }>;
type Environment = Required<Pick<Parameters<Shell['Service']['read']>[1], 'cwd' | 'dialect'>>;
type Settled = Pick<Tally, 'faults' | 'move' | 'notes' | 'reasons'> & { readonly script: Script; readonly rules: readonly string[] };
interface Progress extends Pick<Tally, 'faults' | 'move' | 'notes'> {
    readonly trail: Array.NonEmptyReadonlyArray<{ readonly script: Script; readonly by: readonly string[] }>;
    readonly written: Option.Option<Pick<Tally, 'move' | 'notes'>>;
}
interface Edits extends Pick<Tally, 'edits' | 'faults'> {
    readonly script: Option.Option<Script>;
    readonly failed: readonly string[];
}
interface Result extends Pick<Tally, 'faults' | 'notes' | 'reasons'> {
    readonly instead: Option.Option<Action>;
    readonly rules: readonly string[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const byRun = Order.mapInput(Number.Order, ({ run }: Pick<typeof Action.cases.Shell.Type, 'run'>) => Action.cases.Shell.fields.run.literals.indexOf(run));
const Tally = Struct.makeReducer({
    reasons: Array.getReadonlyReducerConcat<Finding>(),
    notes: Array.getReadonlyReducerConcat<Heard>(),
    faults: Array.getReadonlyReducerConcat<string>(),
    edits: Array.getReadonlyReducerConcat<Edit & { readonly rule: string }>(),
    move: Reducer.make<Move>((self, that) => Ordering.match(byRun(self, that), { onLessThan: () => that, onEqual: () => ({ ...self, notes: [...self.notes, ...that.notes] }), onGreaterThan: () => self }), { run: 'foreground', notes: [] }),
    drop: Array.getReadonlyReducerConcat<string>(),
    rename: Record.makeReducerUnion<string, string>(Combiner.last()),
    ensure: Array.getReadonlyReducerConcat<Ensure>(),
});
const Compiled = Struct.makeReducer({
    kinds: Array.getReadonlyReducerConcat<Kind>(),
    shell: Array.getReadonlyReducerConcat<(call: Call) => Effect.Effect<Tally, never, Requirements>>(),
    others: Array.getReadonlyReducerConcat<(action: Action) => Effect.Effect<Tally, never, Requirements>>(),
});

// --- [MODELS] --------------------------------------------------------------------------

const Decision = Data.taggedEnum<Decision>();
const Scope = Data.taggedEnum<Scope>();
const scopes: Record<Tally['notes'][number]['once'], (heard: Pick<Action, 'agent'>) => Scope> = { session: () => Scope.Session(), agent: Scope.Agent, call: () => Scope.Call() };

// --- [SERVICES] ------------------------------------------------------------------------

class Policy {
    static readonly Decision = Decision;

    readonly #compiled: Compiled;
    readonly #told = Ref.makeUnsafe(HashSet.empty<{ readonly said: Omit<Finding, 'rules'>; readonly scope: Scope }>());

    constructor(...tables: Table[]) {
        const rules = Record.filter(Record.makeReducerUnion<string, Table[string]>(Combiner.last()).combineAll(tables), Predicate.isNotNull);
        this.#compiled = Compiled.combineAll(Record.collect(rules, compile));
    }

    appliesTo(kind: Action['_tag']) {
        return this.#compiled.kinds.includes(kind);
    }

    forget(agent: Action['agent']) {
        return Ref.update(
            this.#told,
            HashSet.filter(({ scope }) => !Equal.equals(scope, Scope.Agent({ agent }))),
        );
    }

    clear() {
        return Ref.set(this.#told, HashSet.empty());
    }

    decide<E, R>(action: Action, environment: Effect.Effect<Environment, E, R>) {
        const { shell, others } = this.#compiled;
        const decided = Action.matchOrElse(action, { Shell: (call) => decideShell(call, shell, environment) }, (other) =>
            Effect.map(
                Effect.forEach(others, (decide) => decide(other)),
                (sums): Result => ({ ...Tally.combineAll(sums), rules: [], instead: Option.none() }),
            ),
        );
        return Effect.flatMap(decided, ({ reasons, notes, faults, instead, rules }) =>
            Effect.map(this.#fresh(action.agent, notes), (fresh) => {
                const told = { notes: fresh, faults: Array.dedupe(faults) };
                return Array.match(Array.dedupe(reasons), {
                    onNonEmpty: (given) => Decision.Deny({ ...told, reasons: given }),
                    onEmpty: () => Option.match(instead, { onNone: () => Decision.Allow(told), onSome: (restated) => Decision.Rewrite({ ...told, action: restated, rules }) }),
                });
            }),
        );
    }

    #fresh(agent: Action['agent'], notes: Tally['notes']) {
        return Ref.modify(this.#told, (heard) => {
            const keyed = notes.map(({ outcome, once }) => ({ outcome, key: { said: Struct.omit(outcome, ['rules']), scope: scopes[once]({ agent }) } }));
            const fresh = Array.dedupeWith(keyed, (left, right) => Equal.equals(left.key.said, right.key.said)).filter(({ key }) => !HashSet.has(heard, key));
            return [fresh.map(({ outcome }) => outcome), HashSet.union(heard, HashSet.fromIterable(fresh.map(({ key }) => key).filter(({ scope }) => !Scope.$is('Call')(scope))))] as const;
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeFinding = (rules: Array.NonEmptyReadonlyArray<string>, { subject, reason, values = {}, next }: Said & Pick<Finding, 'reason'>): Finding => ({
    rules,
    subject,
    reason,
    values,
    next: Option.fromUndefinedOr(next),
});
const isFrom =
    (rules: readonly string[]) =>
    ({ outcome }: Heard): boolean =>
        outcome.rules.some((rule) => rules.includes(rule));
const withdraw = (rules: readonly string[], move: Move, fallback: Move): Move => (Array.isReadonlyArrayNonEmpty(move.notes) && move.notes.every(isFrom(rules)) ? fallback : { ...move, notes: move.notes.filter(Predicate.not(isFrom(rules))) });
const message = <E>(cause: Cause.Cause<E>) => Cause.prettyErrors(cause).map(Struct.get('message')).join('; ');
const evaluate = (rule: string) => {
    const lift = Match.type<Verdict<Kind> | FlagEdit>().pipe(
        Match.when({ deny: Match.string }, ({ deny, ...said }): Partial<Tally> => ({ reasons: [makeFinding([rule], { ...said, reason: deny })] })),
        Match.when({ run: Match.string }, ({ run, note, ...said }): Partial<Tally> => ({ move: { run, notes: [{ outcome: makeFinding([rule], { ...said, reason: note }), once: 'call' }] } })),
        Match.when({ note: Match.string }, ({ note, once, ...said }): Partial<Tally> => ({ notes: [{ outcome: makeFinding([rule], { ...said, reason: note }), once }] })),
        Match.when({ edit: Predicate.isFunction }, ({ edit }): Partial<Tally> => ({ edits: [{ rule, edit }] })),
        Match.when({ ensure: Match.defined }, (ensure): Partial<Tally> => ({ ensure: [ensure] })),
        Match.orElse((stated): Partial<Tally> => stated),
    );
    return (verdicts: () => Verdicts<Verdict<Kind> | FlagEdit>): Effect.Effect<Tally, never, Requirements> =>
        Effect.suspend(() => {
            const given = verdicts();
            return Effect.isEffect(given) ? given : Effect.succeed(given);
        }).pipe(
            Effect.map((given) => Tally.combineAll(given.map((verdict) => ({ ...Tally.initialValue, ...lift(verdict) })))),
            Effect.catchCause((cause) => Effect.succeed({ ...Tally.initialValue, faults: [`${rule}: no verdict, ${message(cause)}`] })),
        );
};
const flagEdits =
    (rule: string, invocation: Invocation, anchor: Option.Option<NonNullable<Parameters<Editor['after']>[0]>>) =>
    (said: Tally): Tally => {
        const placed = Array.filterMap(
            invocation.flags,
            Filter.fromPredicateOption((bound) => Option.map(bound.spelled.node, (word) => ({ bound, word }))),
        );
        const respelled = (Array.isReadonlyArrayNonEmpty(placed) ? Array.groupWith(placed, (left, right) => Equal.equals(left.word, right.word)) : []).flatMap((group) => {
            const { word, bound: first } = Array.headNonEmpty(group);
            const parts = Array.map(group, ({ bound }) => {
                const to = Array.findFirst(Record.toEntries(said.rename), ([from, name]) => (bound.spells(from) && name !== bound.spelling ? Option.some(name) : Option.none()));
                const [name, value] = [
                    Option.getOrElse(to, () => bound.spelling),
                    Option.toArray(
                        Option.flatMap(
                            Array.findFirst(bound.values, ({ node }) => Option.isNone(node)),
                            Struct.get('text'),
                        ),
                    ),
                ];
                return Match.value({ dropped: bound.spells(...said.drop), short: !bound.spelling.startsWith('--') && !name.startsWith('--'), long: name.startsWith('--') }).pipe(
                    Match.when({ dropped: true }, () => ({ changed: true, name, letters: '', words: Array.empty<string>(), gone: Array.getSomes(bound.values.map(Struct.get('node'))) })),
                    Match.when({ short: true }, () => ({ changed: Option.isSome(to), name, letters: [name.slice(1), ...value].join(''), words: [], gone: [] })),
                    Match.when({ long: true }, () => ({ changed: Option.isSome(to), name, letters: '', words: [[name, ...value].join('=')], gone: [] })),
                    Match.orElse(() => ({ changed: Option.isSome(to), name, letters: '', words: [name, ...value], gone: [] })),
                );
            });
            const [letters, { name }] = [parts.map(Struct.get('letters')).join(''), Array.headNonEmpty(parts)];
            const target = Option.match(Array.last(parts.flatMap(Struct.get('gone'))), { onNone: () => word, onSome: (value) => [word, value] as const });
            const written = (editor: Editor) =>
                Array.match([...parts.flatMap(Struct.get('words')), ...(letters === '' ? [] : [`-${letters}`])], {
                    onEmpty: () => editor.remove(target),
                    onNonEmpty: (given) => editor.replace(target, given),
                });
            const prefixed = Option.map(
                Option.filter(Array.head(word.parts), (part) => part.type === 'Lit' && part.value === `${first.spelling}=`),
                (part) => (editor: Editor) => editor.replace(part, [name.startsWith('--') ? `${name}=` : name]),
            );
            return Match.value({ changed: parts.some(Struct.get('changed')), literal: Option.isSome(first.spelled.text), dropped: first.spells(...said.drop) }).pipe(
                Match.when({ changed: false }, () => []),
                Match.whenOr({ literal: true }, { dropped: true }, () => [written]),
                Match.orElse(() => Option.toArray(prefixed)),
            );
        });
        const ensured = said.ensure.filter(({ ensure, unless = [] }) => !invocation.has(Array.headNonEmpty(ensure), ...unless)).flatMap(({ ensure }) => Option.toArray(anchor).map((word) => (editor: Editor) => editor.after(word, ensure)));
        const edits = [...respelled, ...ensured];
        return { ...said, drop: [], rename: {}, ensure: [], edits: [...said.edits, ...(Array.isReadonlyArrayNonEmpty(edits) ? [{ rule, edit: (editor: Editor) => edits.map((edit) => edit(editor)) }] : [])] };
    };
const compileProgram = (rule: string, { program, aliases = [], path = [], ...row }: ProgramRow): Compiled['shell'][number] => {
    const [names, toTally] = [new Set([program, ...aliases]), evaluate(rule)];
    const stated = (invocation: Invocation) => Array.take([...invocation.subcommands, ...invocation.operands.map(({ word }) => word).filter((word) => !invocation.rest.includes(word))], path.length);
    const select = (invocation: Invocation) => {
        const named = stated(invocation);
        const running = Match.value(invocation.program).pipe(
            Match.tag('External', 'Builtin', ({ name }) => names.has(name)),
            Match.orElse(() => false),
        );
        const anchor = Option.flatMap(
            Option.orElse(Array.last(named), () => Array.head(invocation.words)),
            ({ node }) => node,
        );
        return Option.liftPredicate({ invocation, anchor }, () => running && named.length === path.length && Array.zip(path, named).every(([part, word]) => word.spells(...Array.ensure(part))));
    };
    const decide = Match.value(row).pipe(
        Match.when({ decide: Predicate.isFunction }, (given) => given.decide),
        Match.when({ deny: Match.string }, ({ when = [], unless = [], ...denial }) => (invocation: Invocation) => {
            const own = invocation.flags.filter(({ depth }) => depth >= path.length);
            const flags = Array.dedupe(own.filter((bound) => bound.spells(...when)).flatMap(({ spelled }) => Option.toArray(spelled.text)));
            return (Array.isReadonlyArrayEmpty(when) || own.some((bound) => bound.spells(...when))) && !own.some((bound) => bound.spells(...unless)) ? [{ ...denial, subject: [...Option.toArray(invocation.name), ...Array.getSomes(stated(invocation).map(({ text }) => text)), ...flags].join(' ') }] : [];
        }),
        Match.orElse((flagEdit) => () => [flagEdit]),
    );
    return (call) =>
        Effect.forEach(Array.filterMap(call.invocations, Filter.fromPredicateOption(select)), ({ invocation, anchor }) =>
            Effect.map(
                toTally(() => decide(invocation, call)),
                flagEdits(rule, invocation, anchor),
            ),
        ).pipe(Effect.map(Tally.combineAll));
};
const compileScript = (rule: string, row: ScriptRow): Compiled['shell'][number] => {
    const [decide, toTally] = ['decide' in row ? row.decide : () => [row], evaluate(rule)];
    return (call) => toTally(() => decide(call.script, call));
};
const compileAction = <K extends NonShell>(rule: string, row: ActionRow<K>): Compiled['others'][number] => {
    const [is, toTally] = [Action.guards[row.action], evaluate(rule)];
    const decide = 'decide' in row ? (action: (typeof Action.cases)[K]['Type']) => row.decide(action) : () => [row];
    return (action) => (is(action) ? toTally(() => decide(action)) : Effect.succeed(Tally.initialValue));
};
const compile = (rule: string, row: NonNullable<Table[string]>): Compiled =>
    Match.value(row).pipe(
        Match.when({ program: Match.string }, (given) => ({ kinds: ['Shell' as const], shell: [compileProgram(rule, given)], others: [] })),
        Match.when({ action: 'Shell' }, (given) => ({ kinds: ['Shell' as const], shell: [compileScript(rule, given)], others: [] })),
        Match.orElse((given) => ({ kinds: [given.action], shell: [], others: [compileAction(rule, given)] })),
    );
const decideShell = Effect.fnUntraced(function* <E, R>(action: Call['action'], rounds: Compiled['shell'], environment: Effect.Effect<Environment, E, R>) {
    const [shell, path, { dialect, cwd }] = yield* Effect.all([Shell, Path.Path, environment]);
    const written = yield* shell.read(action.command, { dialect, cwd });
    const [asked, words] = [{ run: action.run, notes: [] }, Number.sumAll((yield* written.invocations).flatMap(({ leaves }) => leaves).map((invocation) => invocation.words.length))];
    const attempt = (script: Script, edits: Edits['edits']) => Effect.exit(shell.edit(script, (editor, within) => edits.flatMap(({ edit }) => edit(editor, within))));
    const apply = (script: Script) =>
        Effect.fnUntraced(function* (held: Edits, edit: Edits['edits'][number]) {
            const joined = yield* attempt(script, [...held.edits, edit]);
            const alone = Exit.isFailure(joined) && Array.isReadonlyArrayNonEmpty(held.edits) ? yield* attempt(script, [edit]) : joined;
            return Match.value({ joined, alone, idle: Option.exists(held.script, ({ source }) => source === script.source) }).pipe(
                Match.when({ joined: Exit.isSuccess }, ({ joined: { value } }): Edits => ({ ...held, edits: [...held.edits, edit], script: Option.some(value) })),
                Match.when({ alone: Exit.isSuccess, idle: true }, ({ alone: { value } }): Edits => ({ ...held, edits: [edit], script: Option.some(value) })),
                Match.when({ alone: Exit.isFailure }, ({ alone: { cause } }): Edits => ({ ...held, failed: [...held.failed, edit.rule], faults: [...held.faults, `${edit.rule}: rewrite not applied, ${message(cause)}`] })),
                Match.orElse(() => held),
            );
        });
    const round = Effect.fnUntraced(function* ({ trail, move: reached, notes: told, faults: failed, written: first }: Progress): Effect.fn.Return<readonly [readonly Settled[], Option.Option<Progress>], Effect.Error<Script['invocations']>, Requirements> {
        const { script } = Array.lastNonEmpty(trail);
        const invocations = (yield* script.invocations).flatMap(({ leaves }) => leaves);
        const sum = Tally.combineAll(yield* Effect.forEach(rounds, (decide) => decide({ action, script, invocations, cwd, shell, path, run: reached.run })));
        const edited = yield* Effect.reduce(Array.isReadonlyArrayNonEmpty(sum.reasons) ? [] : sum.edits, (): Edits => ({ edits: [], script: Option.none(), faults: [], failed: [] }), apply(script));
        const [before, by] = [Array.dedupe(trail.flatMap((seen) => seen.by)), edited.edits.map((each) => each.rule)];
        const editors = Array.dedupe([...before, ...by]);
        const held = { move: Order.max<Tally['move']>(byRun)(reached, withdraw(edited.failed, sum.move, Tally.initialValue.move)), notes: [...told, ...sum.notes.filter(Predicate.not(isFrom(edited.failed)))], faults: [...failed, ...sum.faults, ...edited.faults] };
        const kept = Option.getOrElse(first, () => ({ move: held.move, notes: held.notes }));
        const rewritten = Option.filter(edited.script, ({ source }) => source !== script.source);
        const sources = [...trail.map((seen) => seen.script.source), ...Option.toArray(rewritten).map(({ source }) => source)];
        const revert = (how: string) =>
            [[{ move: withdraw(editors, kept.move, asked), notes: kept.notes.filter(Predicate.not(isFrom(editors))), script: Array.headNonEmpty(trail).script, reasons: [], rules: [], faults: [...held.faults, `${editors.join(', ')}: rewrites ${how}, call ran as written`] }], Option.none()] as const;
        return Match.value({ denied: Array.isReadonlyArrayNonEmpty(sum.reasons), rewritten: Option.getOrUndefined(rewritten), cycled: new Set(sources).size < sources.length, endless: trail.length >= editors.length * Math.max(1, words) + 2, moved: held.move.run !== reached.run }).pipe(
            Match.when(
                { denied: true },
                () => [[{ ...held, notes: sum.notes, script, rules: [], reasons: Array.match(before, { onEmpty: () => sum.reasons, onNonEmpty: (rules) => [makeFinding(rules, { subject: 'call', reason: 'refused after rewrite', values: { rewrite: script.source } }), ...sum.reasons] }) }], Option.none()] as const,
            ),
            Match.when({ rewritten: Match.defined, cycled: true }, () => revert(`undo each other (${sources.join(' then ')})`)),
            Match.when({ rewritten: Match.defined, endless: true }, () => revert(`never settle (${trail.length} rounds, last ${sources.at(-1)})`)),
            Match.when({ rewritten: Match.defined }, ({ rewritten: next }) => [[], Option.some({ ...held, written: Option.some(kept), trail: Array.append(trail, { script: next, by }) })] as const),
            Match.when({ moved: true }, () => [[], Option.some({ ...held, written: Option.some(kept), trail })] as const),
            Match.orElse(() => [[{ ...held, script, rules: before, reasons: [] }], Option.none()] as const),
        );
    });
    const { script, move, notes, faults, reasons, rules } = yield* Stream.paginate({ trail: [{ script: written, by: [] }], move: asked, notes: [], faults: [], written: Option.none() }, round).pipe(
        Stream.runLast,
        Effect.map(Option.getOrElse((): Settled => ({ script: written, move: asked, notes: [], faults: [], reasons: [], rules: [] }))),
        Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnvRecord({ ...dialect.environment })),
    );
    const restated = Action.cases.Shell.make({ ...action, command: script.source, run: move.run });
    return {
        reasons,
        faults,
        rules: Array.dedupe([...rules, ...move.notes.flatMap(({ outcome }) => outcome.rules)]),
        notes: [...notes, ...(Array.isReadonlyArrayNonEmpty(reasons) ? [] : move.notes)],
        instead: Option.liftPredicate(restated, () => restated.command !== action.command || restated.run !== action.run),
    } satisfies Result;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Call, type FlagEdit, Policy, type ProgramRow, type Table, type Verdict };
