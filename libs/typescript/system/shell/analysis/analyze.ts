import { Array, Chunk, Combiner, Data, Effect, Equal, Function, HashMap, HashSet, Iterable, Match, MutableRef, Number, Option, Predicate, Record, Ref, Result, Stream, String, Struct, UndefinedOr } from 'effect';
import { BinCmdOperator, CaseOperator, type Command, type Lit, type Node, RedirOperator, type Stmt, walk, type Word } from 'sh-syntax';
import { Arguments } from '#/analysis/arguments';
import { Invocation } from '#/analysis/invocation';
import { State } from '#/analysis/state';
import type { ShellError } from '#/errors';
import { Binding } from '#/evaluation/binding';
import { Expansion } from '#/evaluation/expansion';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import type { Scope } from '#/evaluation/scope';
import type { Usage } from '#/programs/usage';
import { Dialect } from '#/syntax/dialect';
import type { Script } from '#/syntax/script';

// --- [TYPES] ---------------------------------------------------------------------------

type CommandWord = Arguments['subcommands'][number];
type Redirection = Invocation['redirections'][number];
type Channel = 'zero' | 'nonzero' | 'breaks' | 'continues' | 'returns' | 'exits';
type Transfer = (simple: SimpleCommand, invocation: Invocation) => Effect.Effect<Flow, ShellError>;
type Visit = { readonly node: Node; readonly parent: Node | null; readonly prop: string | null };
type Hosts = {
    readonly parse: (source: string, dialect: Script['dialect']) => Effect.Effect<Script, ShellError>;
    readonly probe: (shell: string, environment: Record.ReadonlyRecord<string, string>) => Effect.Effect<Option.Option<Script['dialect']>>;
    readonly read: (path: string) => Effect.Effect<Reading>;
    readonly directory: (path: string) => Effect.Effect<boolean>;
    readonly programs: (program: string) => Effect.Effect<Option.Option<Usage>, ShellError>;
};
type FlowFields = Record.ReadonlyRecord<Channel, Option.Option<State>> & { readonly found: readonly Invocation[] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const modes: Partial<Record<RedirOperator, Redirection['modes']>> = {
    [RedirOperator.RdrIn]: ['read'],
    [RedirOperator.RdrInOut]: ['read', 'write'],
    [RedirOperator.DplIn]: ['duplicate'],
    [RedirOperator.DplOut]: ['duplicate'],
    [RedirOperator.Hdoc]: ['feed'],
    [RedirOperator.DashHdoc]: ['feed'],
    [RedirOperator.WordHdoc]: ['feed'],
    [RedirOperator.RdrOut]: ['write', 'print'],
    [RedirOperator.ClbOut]: ['write', 'print'],
    [RedirOperator.AppOut]: ['write', 'print', 'append'],
    [RedirOperator.AppClob]: ['write', 'print', 'append'],
    [RedirOperator.RdrAll]: ['write'],
    [RedirOperator.RdrAllClob]: ['write'],
    [RedirOperator.AppAll]: ['write', 'append'],
    [RedirOperator.AppAllClob]: ['write', 'append'],
};
const status = '?';
const identifier = /[A-Za-z_]\w*/gu;
const specials = ['PWD', 'OLDPWD', 'HOME', 'IFS'] as const;
const arithmetic: ReadonlySet<string | undefined> = new Set(['ArithmCmd', 'ArithmExp', 'BinaryArithm', 'CallArithm', 'CStyleLoop', 'FlagsArithm', 'LetClause', 'ParenArithm', 'UnaryArithm'] satisfies readonly Node['type'][]);
const subscripts: ReadonlySet<string | null> = new Set(['index', 'offset', 'length', 'subscripts']);
const declarators: ReadonlySet<string | undefined> = new Set(['local', 'declare', 'typeset']);
const chains: Partial<Record<BinCmdOperator, 'zero' | 'nonzero'>> = { [BinCmdOperator.AndStmt]: 'zero', [BinCmdOperator.OrStmt]: 'nonzero' };
const pipes: ReadonlySet<number> = new Set([BinCmdOperator.Pipe, BinCmdOperator.PipeAll]);
const escapes: Record.ReadonlyRecord<string, string> = { '%%': '%', '\\\\': '\\', '\\n': '\n', '\\t': '\t' };

// --- [MODELS] --------------------------------------------------------------------------

type Reading = Data.TaggedEnum<{ Missing: object; Opaque: object; Text: { readonly text: string } }>;
const Reading = Data.taggedEnum<Reading>();

const rebindStatus = ({ zero, nonzero }: Pick<FlowFields, 'zero' | 'nonzero'>) => ({
    zero: Option.map(zero, (state) => state.bind(status, Binding.Known({ value: '0' }))),
    nonzero: Option.map(nonzero, (state) => state.bind(status, Binding.Unknown({ origins: HashSet.empty() }))),
});
const reached = Option.makeReducer(Combiner.make((self: State, that: State) => self.join(that)));
const channels = Struct.Record(['zero', 'nonzero', 'breaks', 'continues', 'returns', 'exits'], reached);
const flowReducer = Struct.makeReducer({ ...channels, found: Array.getReadonlyReducerConcat<Invocation>() });

class Flow extends Data.Class<FlowFields> {
    static readonly none = new Flow(flowReducer.initialValue);

    static of(channel: Channel, state: State, found: readonly Invocation[] = []): Flow {
        return new Flow({ ...flowReducer.initialValue, [channel]: Option.some(state), found });
    }

    static status(zero: Option.Option<State>, nonzero: Option.Option<State>, found: readonly Invocation[] = []): Flow {
        return new Flow({ ...flowReducer.initialValue, ...rebindStatus({ zero, nonzero }), found });
    }

    static havoc(state: State, found: readonly Invocation[]): Flow {
        return Flow.status(Option.some(state.havoc()), Option.some(state.havoc()), found);
    }

    static join(joining: readonly Flow[]): Flow {
        return new Flow(flowReducer.combineAll(joining));
    }

    prepend(found: readonly Invocation[]): Flow {
        return new Flow({ ...this, found: [...found, ...this.found] });
    }

    route<C extends Channel>(sources: Record.ReadonlyRecord<C, readonly Channel[]>): Flow {
        return new Flow({ ...this, ...Record.map(sources, (from) => reached.combineAll(from.map((channel) => this[channel]))) });
    }

    map(change: (state: State) => State): Flow {
        return new Flow({ ...this, ...Record.map(channels, (_, channel) => Option.map(this[channel], change)) });
    }

    branch<C extends Channel, E, R>(arms: Record.ReadonlyRecord<C, (state: State) => Effect.Effect<Flow, E, R>>): Effect.Effect<Flow, E, R> {
        return Effect.map(
            Effect.forEach(Record.toEntries(arms), ([channel, arm]) => this[channel].pipe(Option.map(arm), Effect.transposeOption)),
            (ran) => Flow.join([this.route(Record.map(arms, () => [])), ...Array.getSomes(ran)]),
        );
    }

    contain(outer: State): Flow {
        const zero = reached.combineAll([this.zero, this.exits, this.breaks, this.continues, this.returns]);
        const nonzero = reached.combineAll([this.nonzero, this.exits, this.breaks, this.continues, this.returns]);
        return Flow.status(Option.as(zero, outer), Option.as(nonzero, outer), this.found);
    }

    conclude(change: (state: State) => State): Flow {
        const routed = this.route({ zero: ['zero', 'returns'], nonzero: ['nonzero', 'returns'], returns: [], breaks: [], continues: [] }).map(change);
        return new Flow({ ...routed, ...rebindStatus(routed) });
    }

    negate(): Flow {
        const swapped = this.route({ zero: ['nonzero'], nonzero: ['zero'] });
        return new Flow({ ...swapped, ...rebindStatus(swapped) });
    }

    andThen<E, R>(step: (state: State) => Effect.Effect<Flow, E, R>): Effect.Effect<Flow, E, R> {
        return this.route({ zero: ['zero', 'nonzero'], nonzero: [] }).branch({ zero: step });
    }
}

class Context extends Data.Class<{
    readonly hosts: Hosts & { readonly origin: Script; readonly files: Ref.Ref<HashMap.HashMap<string, Option.Option<string>>> };
    readonly script: Script;
    readonly remote: Option.Option<Field>;
    readonly visited: HashSet.HashSet<readonly [Option.Option<Field>, string]>;
    readonly aliased: ReadonlySet<string>;
    readonly calls: ReadonlySet<Stmt>;
    readonly at: Pick<Invocation, 'within' | 'stage' | 'stdin' | 'background' | 'repeated'>;
}> {
    // --- [SITUATION]

    set(at: Partial<Context['at']>): Context {
        return new Context({ ...this, at: { ...this.at, ...at } });
    }

    enter(...frames: Invocation['within']): Context {
        return this.set({ within: [...frames, ...this.at.within] });
    }

    loop(clause: Node, condition: boolean): Context {
        const { source, tree } = this.script;
        return this.set({ repeated: Option.some({ source, start: tree.located(clause.start), end: tree.located(clause.end), condition }) });
    }

    // --- [SOURCE]

    read(script: Script, body: readonly Stmt[] = [], aliased: readonly string[] = []): Context {
        return new Context({ ...this, script, calls: this.calls.union(new Set(body)), aliased: this.aliased.union(new Set(aliased)) });
    }

    open(script: Script, remote: Context['remote'], aliased = this.aliased): Context {
        return new Context({ ...this, script, remote, aliased, visited: HashSet.add(this.visited, [remote, script.source] as const) });
    }

    saw(remote: Context['remote'], source: string): boolean {
        return HashSet.has(this.visited, [remote, source] as const);
    }

    cwd(scope: Scope): Field {
        const held = scope.get('PWD');
        const local = Option.isNone(this.remote);
        const origins = held._tag === 'Unknown' && local ? held.origins : HashSet.empty<Origin>();
        return held._tag === 'Known' && local ? Field.known(held.value) : Field.unknown(Origin.Variable({ name: 'PWD', origins }));
    }

    expand(words: readonly Word[], scope: Scope): readonly [Scope, readonly Expansion[]] {
        return Array.mapAccum(words, scope, (from, word) => {
            const expanded = this.script.expand(word, from);
            return [expanded.scope, expanded.expansion];
        });
    }

    // --- [FILES]

    load(file: string, missing: Option.Option<string> = Option.none()): Effect.Effect<Option.Option<string>> {
        const { files, read } = this.hosts;
        return Effect.gen(function* () {
            const cached = HashMap.get(yield* Ref.get(files), file);
            return yield* Option.match(cached, {
                onSome: Effect.succeed,
                onNone: () =>
                    Effect.map(
                        read(file),
                        Reading.$match({
                            Missing: () => missing,
                            Opaque: () => Option.none(),
                            Text: ({ text }) => Option.some(text),
                        }),
                    ),
            });
        });
    }

    store(file: string, written: Option.Option<string>, append: boolean): Effect.Effect<void> {
        const prior = append ? this.load(file, Option.some('')) : Effect.succeedSome('');
        return Effect.flatMap(prior, (held) => Ref.update(this.hosts.files, HashMap.set(file, Option.map(Option.all([held, written]), Array.join('')))));
    }

    fetch(path: Field, remote: Context['remote']): Effect.Effect<Option.Option<string>> {
        return Option.isSome(remote) ? Effect.succeedNone : Option.match(path.text, { onNone: () => Effect.succeedNone, onSome: (file) => this.load(file) });
    }
}

class SimpleCommand extends Data.Class<{
    readonly stmt: Stmt;
    readonly words: readonly CommandWord[];
    readonly assigns: Invocation['assigns'];
    readonly redirections: readonly Redirection[];
    readonly scope: Scope;
    readonly state: State;
    readonly context: Context;
}> {
    get operands(): Option.Option<readonly string[]> {
        return Option.all(this.words.slice(1).map(Struct.get('text')));
    }

    invoke(program: Invocation['program'], usage: Option.Option<Usage> = Option.none()): Invocation {
        const { context, stmt, words, assigns, redirections } = this;
        const cwd = context.cwd(this.scope);
        const { source, tree } = context.script;
        const args = Arguments.parse(usage, words, cwd);
        const opaque = Invocation.Program.$match(program, { Function: () => false, Builtin: () => args.opaque && Option.isSome(usage), External: () => args.opaque, Unknown: () => true });
        const place = Option.match(context.remote, { onNone: () => Invocation.Place.Local({ cwd }), onSome: (host) => Invocation.Place.Remote({ host }) });
        const node = context.script === context.hosts.origin ? Option.some(stmt) : Option.none();
        return new Invocation({ program, source, start: tree.located(stmt.start), end: tree.located(stmt.end), words, node, assigns, arguments: args, redirections, opaque, inner: [], place, ...context.at });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TRAVERSAL]

const descend = (nodes: readonly Node[]): readonly Visit[] => {
    const visits = MutableRef.make(Chunk.empty<Visit>());
    walk(nodes, (node, parent, prop) => {
        MutableRef.update(visits, Chunk.append({ node, parent, prop }));
        return node.type !== 'CmdSubst' && node.type !== 'ProcSubst';
    });
    return Chunk.toReadonlyArray(MutableRef.get(visits));
};
const lex = ({ node, parent, prop }: Visit): readonly string[] =>
    node.type === 'Word' && (arithmetic.has(parent?.type) || subscripts.has(prop)) ? node.parts.flatMap((part) => (part.type === 'DblQuoted' ? part.parts : [part])).flatMap((part) => (part.type === 'Lit' || part.type === 'SglQuoted' ? (part.value.match(identifier) ?? []) : [])) : [];
const forget = (node: Node, state: State): State =>
    descend([node])
        .flatMap(lex)
        .reduce((held, name) => held.bind(name, Binding.Unknown({ origins: HashSet.make(Origin.Arithmetic()) })), state);
const limit = (clause: Node, state: State, context: Context): ReadonlySet<string> => {
    const held = HashMap.toValues(state.variables.listed).flatMap(({ values }) => Array.fromIterable(values).flatMap(Binding.$match({ Known: ({ value }) => [value], Listed: ({ items }) => items, Unset: () => [], Unknown: () => [] })));
    const written = descend([clause]).flatMap(({ node }) => (node.type === 'Word' ? Option.toArray(Expansion.text(Expansion.expand(node, context.script.dialect).expansion)) : []));
    return new Set([...held, ...written]);
};
const pass = (words: readonly CommandWord[]): State['positional'] => (words.every(({ exact }) => exact) ? Option.some(words.map(({ binding }) => binding)) : Option.none());

// --- [REDIRECTIONS]

const opens = (redirection: Redirection, descriptor: string, ...some: Redirection['modes']): boolean => Option.getOrElse(redirection.descriptor, () => descriptor) === descriptor && some.some((mode) => redirection.modes.includes(mode));
const redirect = (stmt: Stmt, scope: Scope, context: Context): readonly Redirection[] =>
    stmt.redirs.map(({ op, n, word, hdoc }) => {
        const expanded = Option.map(Option.fromNullOr(hdoc ?? word), (held) => context.script.expand(held, scope).expansion);
        const written = Option.flatMap(expanded, (expansion) => (expansion._tag === 'Expanded' ? Array.head(expansion.fields) : Option.some(Field.unknown(Origin.Unsupported()))));
        const text = Option.flatMap(expanded, Expansion.text).pipe(Option.map((body) => (hdoc === null ? `${body}\n` : body)));
        const held = modes[op] ?? [];
        const cwd = context.cwd(scope);
        return {
            modes: held,
            descriptor: Option.map(Option.fromNullOr(n), ({ value }) => value),
            target: held.includes('duplicate') ? written : Option.map(written, (field) => field.resolve(cwd)),
            text,
        };
    });
const supply = (redirections: readonly Redirection[], inherited: Invocation['stdin']): Invocation['stdin'] =>
    Option.match(
        Array.findLast(redirections, (redirection) => opens(redirection, '0', 'read', 'feed', 'duplicate')),
        {
            onNone: () => inherited,
            onSome: (redirection) => {
                const copied = redirection.modes.includes('duplicate');
                const unknown = Field.unknown(Origin.Unsupported());
                const path = Option.getOrElse(redirection.target, () => unknown);
                return Match.value({ fed: redirection.modes.includes('feed'), closed: Option.contains(path.text, copied ? '-' : '/dev/null') }).pipe(
                    Match.when({ fed: true }, () => Invocation.Stdin.Text({ text: redirection.text })),
                    Match.when({ closed: true }, () => Invocation.Stdin.Closed()),
                    Match.orElse(() => Invocation.Stdin.File({ path: copied ? unknown : path })),
                );
            },
        },
    );
const record = (invocation: Invocation, context: Context, printed: Option.Option<string>): Effect.Effect<void> => {
    const { redirections, stdin } = invocation;
    const copies = invocation.arguments.flags.length === 0 && Option.exists(invocation.arguments.input, ({ roles }) => roles.includes('copy'));
    const copied = Option.filter(stdin._tag === 'Text' ? stdin.text : Option.none<string>(), () => copies);
    const output = Option.orElse(printed, () => copied);
    const redirected = redirections.flatMap((redirection) => (redirection.modes.includes('write') ? [{ target: redirection.target, written: Option.filter(output, () => opens(redirection, '1', 'print')), append: redirection.modes.includes('append') }] : []));
    const targets = [...invocation.arguments.effects.writes.map((field) => ({ target: Option.some(field), written: copied, append: false })), ...redirected];
    const files = targets.flatMap(({ target, written, append }) => target.pipe(Option.flatMap(Struct.get('text')), Option.toArray).map((file) => ({ file, written, append })));
    return (Option.isNone(context.remote) ? Effect.forEach(files, ({ file, written, append }) => context.store(file, written, append), { discard: true }) : Effect.void).pipe(Effect.asVoid);
};

// --- [EXECUTION]

const iterate = (entry: State, thresholds: ReadonlySet<string>, round: (head: State) => Effect.Effect<Flow, ShellError>): Effect.Effect<Flow, ShellError> =>
    Stream.paginate(entry, (head) =>
        Effect.map(round(head), (flow) => {
            const wider = head.widen(Option.match(flow.continues, { onNone: () => head, onSome: (again) => head.join(again) }), thresholds);
            return [[flow], Equal.equals(wider, head) ? Option.none() : Option.some(wider)] as const;
        }),
    ).pipe(
        Stream.runFold(
            () => Flow.none,
            (seen, flow) => flow.prepend(seen.found),
        ),
        Effect.map((flow) => flow.route({ zero: ['zero', 'breaks'], nonzero: ['nonzero', 'breaks'], breaks: [], continues: [] })),
    );
const cycle = (flow: Flow): Flow => flow.route({ continues: ['continues', 'zero', 'nonzero'], zero: [], nonzero: [] });
const repeat =
    (clause: Extract<Command, { readonly do: readonly Stmt[] }>, enter: (head: State) => State) =>
    (state: State, context: Context): Effect.Effect<Flow, ShellError> =>
        iterate(enter(state), limit(clause, state, context), (head) => Effect.map(run(clause.do, enter(head), context.loop(clause, false)), (flow) => Flow.join([Flow.of('zero', head), cycle(flow)])));
const concretize = (nodes: readonly Node[], state: State, context: Context) =>
    Effect.fnUntraced(function* (each: (scope: Scope) => Effect.Effect<Flow, ShellError>): Effect.fn.Return<Flow, ShellError> {
        const visits = descend(nodes);
        const names = [...specials, ...visits.flatMap((held) => (held.node.type === 'ParamExp' ? Array.fromNullishOr(held.node.param?.value) : lex(held)))];
        const bodies = visits.flatMap(({ node }) => (node.type === 'CmdSubst' || node.type === 'ProcSubst' ? [node] : []));
        const flows = yield* Effect.forEach(bodies, (body) => run(body.stmts, state, context.enter(Invocation.Within.Substitution()).set({ stage: Option.none() })));
        const printers = flows.map(({ found }) => Array.dedupe(found.flatMap(({ leaves }) => leaves).flatMap((leaf) => (leaf.inner.length === 0 ? [leaf.label] : []))));
        const scopes = state.split(names, HashMap.fromIterable<Node, readonly string[]>(Array.zip(bodies, printers)));
        return Flow.join(yield* Effect.forEach(scopes, each)).prepend(flows.flatMap(({ found }) => found));
    });
const run = (stmts: readonly Stmt[], state: State, context: Context): Effect.Effect<Flow, ShellError> =>
    Effect.reduce(
        stmts,
        () => Flow.of('zero', state),
        (flow, stmt) => flow.andThen((next) => perform(stmt, next, context)),
    );
const perform = (stmt: Stmt, state: State, context: Context): Effect.Effect<Flow, ShellError> => {
    const detached = stmt.background ? context.set({ background: true, stdin: Invocation.Stdin.Closed() }) : context;
    const flow = Option.match(Option.fromNullOr(stmt.cmd), {
        onNone: () => (Array.isArrayNonEmpty(stmt.redirs) ? concretize(stmt.redirs, state, detached)(() => Effect.succeed(Flow.status(Option.some(state), Option.none()))) : Effect.succeed(Flow.status(Option.some(state), Option.none()))),
        onSome: (cmd) => (cmd.type !== 'CallExpr' && Array.isArrayNonEmpty(stmt.redirs) ? concretize(stmt.redirs, state, detached)((scope) => dispatch(cmd)(stmt, state, detached.set({ stdin: supply(redirect(stmt, scope, detached), detached.at.stdin) }))) : dispatch(cmd)(stmt, state, detached)),
    });
    return Effect.map(flow, (done) => {
        const ran = stmt.background ? Flow.status(Option.some(state), Option.none(), done.found) : done;
        return stmt.negated ? ran.negate() : ran;
    });
};
const stages = (stmt: Stmt | null): readonly Stmt[] => (stmt?.cmd?.type === 'BinaryCmd' && pipes.has(stmt.cmd.op) && !stmt.negated ? [...stages(stmt.cmd.x), ...stages(stmt.cmd.y)] : Array.fromNullishOr(stmt));
const nest = Effect.fnUntraced(function* (simple: SimpleCommand, invocation: Invocation): Effect.fn.Return<Invocation, ShellError> {
    const { stdin } = invocation;
    const { context } = simple;
    const name = Option.getOrElse(invocation.name, () => '');
    const entered = Option.map(Array.last(invocation.arguments.collect('directory').flatMap(({ words }) => words)), ({ field }) => field.resolve(context.cwd(simple.scope)).text);
    const pwd = Option.map(entered, Binding.from);
    const [scope, state] = Option.match(pwd, { onNone: () => [simple.scope, simple.state] as const, onSome: (binding) => [simple.scope.set('PWD', binding), simple.state.bind('PWD', binding)] as const });
    const assignedEnv = simple.assigns.reduce((held, assigned) => held.assign(assigned.name, HashSet.make(assigned.value.binding), true), state);
    const unsetEnv = invocation.arguments
        .collect('unset')
        .flatMap(({ words }) => Array.filterMap(words, ({ text }) => Result.fromOption(text, Function.constVoid)))
        .reduce((held, key) => held.bind(key, Binding.Unset()), assignedEnv);
    const environment = invocation.arguments
        .collect('assignment')
        .flatMap(({ words }) => words)
        .reduce(
            (held, word) =>
                String.indexOf(word.field.prefix, '=').pipe(
                    Option.filter((cut) => cut > 0),
                    Option.match({
                        onNone: () => held,
                        onSome: (cut) => {
                            const key = word.field.prefix.slice(0, cut);
                            const value = Option.match(word.text, { onNone: () => Binding.Unknown({ origins: word.field.origins }), onSome: (text) => Binding.Known({ value: text.slice(cut + 1) }) });
                            return held.assign(key, HashSet.make(value), true);
                        },
                    }),
                ),
            unsetEnv,
        );
    const inside = context.enter(Invocation.Within.Wrapper({ name })).set({ stage: Option.none(), background: false });
    const consumed = Option.exists(invocation.arguments.input, ({ roles }) => roles.includes('command'));
    const commandContext = inside.set({ stdin: consumed ? Invocation.Stdin.Closed() : stdin });
    const commands = yield* Effect.forEach(invocation.arguments.commands, (words) => {
        const listed = new SimpleCommand({ ...simple, words, assigns: [], scope, state: environment, context: commandContext });
        const program = Option.flatMap(Array.head(words), Struct.get('text')).pipe(Option.map((written) => written.slice(written.lastIndexOf('/') + 1)));
        return Option.match(program, {
            onNone: () => Effect.succeed(listed.invoke(Invocation.Program.Unknown({ origin: Origin.Command({ name: Option.none() }) }))),
            onSome: (short) => Effect.flatMap(commandContext.hosts.programs(short), (usage) => nest(listed, listed.invoke(Invocation.Program.External({ name: short }), usage))),
        });
    });
    const remote = Option.map(invocation.arguments.host, Struct.get('field')).pipe(Option.orElse(() => context.remote));
    const shell = Option.flatMap(Array.head(invocation.words), Struct.get('text')).pipe(Option.getOrElse(() => name));
    const fed = stdin._tag === 'Text' ? { source: Effect.succeed(stdin.text), stdin: Invocation.Stdin.Text({ text: Option.none() }) } : { source: Effect.succeedNone, stdin };
    const inner = yield* Effect.forEach(
        [
            ...invocation.arguments.scripts.map((script) => ({ ...script, source: Effect.succeed(script.text), frames: [], stdin })),
            ...invocation.arguments.files.flatMap((file) => (file.shell ? [{ ...file, source: context.fetch(file.path, remote), frames: Option.toArray(file.path.text).map((path) => Invocation.Within.File({ path })), stdin }] : [])),
            ...Option.toArray(invocation.arguments.input).flatMap(({ roles }) => (roles.includes('script') || roles.includes('shell') ? [{ ...fed, shell: roles.includes('shell'), zero: Option.none(), operands: invocation.arguments.operands.map(({ word }) => word), frames: [] }] : [])),
        ],
        Effect.fnUntraced(function* (body) {
            const probed = Option.isSome(remote) ? Option.some(Dialect.posix('sh', {})) : yield* context.hosts.probe(body.shell ? shell : 'sh', context.script.dialect.environment);
            const source = yield* Option.filter(yield* body.source, (written) => !context.saw(remote, written)).pipe(Effect.fromOption);
            const script = yield* Effect.fromOption(yield* Effect.option(context.hosts.parse(source, yield* Effect.fromOption(probed))));
            const zero = Option.flatMap(body.zero, Struct.get('text')).pipe(Option.getOrElse(() => script.dialect.binary));
            const start = Option.isSome(remote) ? new State({ ...environment.havoc(), positional: Option.some([]), name: 'sh' }) : environment.enter(script, pass(body.operands), zero);
            return (yield* run(
                script.tree.syntax.stmts,
                start,
                inside
                    .open(script, remote, new Set())
                    .enter(...body.frames)
                    .set({ stdin: body.stdin }),
            )).found;
        }, Effect.catchNoSuchElement),
    );
    return new Invocation({ ...invocation, inner: [...commands, ...Array.getSomes(inner).flat()], opaque: invocation.opaque || inner.some(Option.isNone) });
});

// --- [BUILTINS]

const spawn =
    (print: (words: readonly string[]) => Option.Option<string>): Transfer =>
    (simple, invocation) =>
        nest(simple, invocation).pipe(
            Effect.tap(() => record(invocation, simple.context, Option.flatMap(simple.operands, print))),
            Effect.map((nested) => Flow.status(Option.some(simple.state), Option.some(simple.state), [nested])),
        );
const end =
    (zero: (simple: SimpleCommand) => Option.Option<State>, nonzero: (simple: SimpleCommand) => Option.Option<State>): Transfer =>
    (simple, invocation) =>
        Effect.succeed(Flow.status(zero(simple), nonzero(simple), [invocation]));
const leave =
    (channel: 'breaks' | 'continues' | 'returns' | 'exits'): Transfer =>
    (simple, invocation) =>
        Effect.succeed(Flow.of(channel, simple.state, [invocation]));
const keep = ({ state }: SimpleCommand) => Option.some(state);
const assign =
    (names: (operands: readonly string[]) => readonly string[], binding: Binding) =>
    ({ state, operands }: SimpleCommand) =>
        operands.pipe(Option.match({ onNone: () => state.havoc(), onSome: (given) => names(given).reduce((held, name) => held.bind(name, binding), state) }), Option.some);
const chdir: Transfer = (simple, invocation) => {
    const { state, scope, operands, context } = simple;
    const named = Option.filter(operands, (given) => given.length <= 1 && !given.some((operand) => operand.startsWith('-')));
    const target = Option.flatMap(named, (given) => Option.orElse(Array.head(given), () => scope.text('HOME')));
    const path = Option.flatMap(target, (directory) => (directory.startsWith('/') ? Option.some(directory) : Option.map(scope.text('PWD'), (base) => `${base}/${directory}`)));
    const moved = Option.map(path, (written) => Option.getOrElse(Field.known(written).resolve(Field.known('/')).text, () => written));
    const pwd = Binding.from(moved);
    const present = Option.isSome(context.remote) ? Effect.succeed(false) : Option.match(moved, { onNone: () => Effect.succeed(false), onSome: context.hosts.directory });
    return Effect.map(present, (entered) => Flow.status(Option.some(state.bind('OLDPWD', scope.get('PWD')).bind('PWD', pwd)), entered ? Option.none() : Option.some(state), [invocation]));
};
const include: Transfer = Effect.fnUntraced(
    function* (simple, invocation) {
        const { context, state } = simple;
        const file = yield* Effect.fromOption(Array.head(invocation.arguments.files));
        const path = yield* Effect.fromOption(file.path.text);
        const source = yield* Option.filter(yield* context.fetch(file.path, context.remote), (written) => !context.saw(context.remote, written)).pipe(Effect.fromOption);
        const script = yield* Effect.fromOption(yield* Effect.option(context.hosts.parse(source, context.script.dialect)));
        const given = Array.isReadonlyArrayNonEmpty(file.operands);
        const flow = yield* run(script.tree.syntax.stmts, given ? state.position(pass(file.operands)) : state, context.open(script, context.remote).enter(Invocation.Within.File({ path })));
        return flow.conclude((after) => (given ? after.position(state.positional) : after)).prepend([invocation]);
    },
    (effect, simple, invocation) => Effect.catchTag(effect, 'NoSuchElementError', () => Effect.succeed(Flow.havoc(simple.state, [new Invocation({ ...invocation, opaque: true })]))),
);
const stray = end(({ state }) => Option.some(state.bind('PWD', Binding.Unknown({ origins: HashSet.empty() }))), keep);
const transfers: Record.ReadonlyRecord<string, Transfer> = {
    ':': end(keep, Option.none),
    true: end(keep, Option.none),
    false: end(Option.none, keep),
    break: leave('breaks'),
    continue: leave('continues'),
    return: leave('returns'),
    exit: leave('exits'),
    cd: chdir,
    chdir,
    pushd: (simple, invocation) => (Option.exists(simple.operands, Predicate.isTupleOf(1)) ? chdir : stray)(simple, invocation),
    popd: stray,
    builtin: (simple, invocation) => {
        const [words = []] = invocation.arguments.commands;
        const name = Option.flatMap(Array.head(words), Struct.get('text'));
        const transfer = Option.filter(name, (held) => simple.context.script.dialect.builtins.has(held)).pipe(Option.flatMap((held) => Record.get(transfers, held)));
        return Option.match(Option.all([name, transfer]), {
            onNone: () => spawn(Option.none)(simple, invocation),
            onSome: ([held, move]) =>
                Effect.flatMap(simple.context.hosts.programs(held), (usage) => {
                    const inner = new SimpleCommand({ ...simple, words });
                    return Effect.map(move(inner, inner.invoke(Invocation.Program.Builtin({ name: held }), usage)), (flow) => new Flow({ ...flow, found: [new Invocation({ ...invocation, inner: flow.found })] }));
                }),
        });
    },
    unset: (simple, invocation) =>
        invocation.has('-f') && !invocation.has('-v')
            ? Effect.succeed(Flow.status(Option.some(simple.state), Option.some(simple.state), [invocation]))
            : end(
                  assign((given) => given.filter((operand) => !operand.startsWith('-')), Binding.Unset()),
                  keep,
              )(simple, invocation),
    set: (simple, invocation) => {
        const updated = Array.isReadonlyArrayNonEmpty(invocation.arguments.rest) ? simple.state.position(pass(invocation.arguments.rest)) : simple.state;
        return Effect.succeed(Flow.status(Option.some(updated), Option.some(simple.state), [invocation]));
    },
    read: end(
        assign((given) => [...given, 'REPLY'], Binding.Unknown({ origins: HashSet.make(Origin.Input()) })),
        keep,
    ),
    shift: end(({ state, operands }) => {
        const places = Option.flatMap(operands, ([written = '1']) => Option.liftPredicate(written, (value) => /^\d+$/u.test(value)).pipe(Option.flatMap(Number.parse), Option.filter(Number.Number.isSafeInteger)));
        return Option.some(state.position(Option.flatMap(state.positional, (held) => Option.map(places, (dropped) => held.slice(dropped)))));
    }, keep),
    source: include,
    '.': include,
    eval: Effect.fnUntraced(function* (simple, invocation) {
        const { context, state } = simple;
        const raw = Option.map(simple.operands, (given) => (given[0] === '--' ? given.slice(1) : given).join(' '));
        const fresh = Option.filter(raw, (source) => !context.saw(context.remote, source));
        const parsed = yield* Option.match(fresh, {
            onNone: () => Effect.succeedNone,
            onSome: (source) => Effect.option(context.hosts.parse(source, context.script.dialect)),
        });
        return yield* Option.match(parsed, {
            onNone: () => Effect.succeed(Flow.havoc(state, [invocation, new SimpleCommand({ ...simple, words: [], assigns: [] }).invoke(Invocation.Program.Unknown({ origin: Origin.Script() }))])),
            onSome: (script) => Effect.map(run(script.tree.syntax.stmts, state, context.open(script, context.remote).enter(Invocation.Within.Eval())), (flow) => flow.prepend([invocation])),
        });
    }),
    echo: spawn((words) => {
        const bare = words[0] === '-n';
        const shown = bare ? words.slice(1) : words;
        return !shown.some((word) => word.includes('\\')) && !Option.exists(Array.head(shown), (word) => word.startsWith('-')) ? Option.some(`${shown.join(' ')}${bare ? '' : '\n'}`) : Option.none();
    }),
    printf: (simple, invocation) =>
        Array.match(
            invocation.arguments.collect('variable').flatMap(({ words }) => words),
            {
                onEmpty: () =>
                    spawn(([format = '', ...args]) => {
                        const tokens = format.split(/(?<token>%%|%s|\\[\\nt])/u);
                        const slots = tokens.filter((token) => token === '%s').length;
                        const rounds = slots === 0 ? 1 : Math.max(1, Math.ceil(args.length / slots));
                        const printed = Array.makeBy(rounds, (round) => Array.mapAccum(tokens, round * slots, (at, token) => (token === '%s' ? [at + 1, args[at] ?? ''] : [at, escapes[token] ?? token]))[1].join(''));
                        return !format.startsWith('-') && tokens.every((token, at) => at % 2 === 1 || !/[%\\]/u.test(token)) ? Option.some(printed.join('')) : Option.none();
                    })(simple, invocation),
                onNonEmpty: (targets) => {
                    const named = Option.all(targets.map(({ text }) => text));
                    const next = Option.match(named, {
                        onNone: () => simple.state.havoc(),
                        onSome: (names) => names.reduce((held, name) => held.bind(name, Binding.Unknown({ origins: HashSet.empty() })), simple.state),
                    });
                    return Effect.succeed(Flow.status(Option.some(next), Option.some(next), [invocation]));
                },
            },
        ),
};

// --- [DISPATCH]

const forms: { readonly [T in Command['type']]: (form: Extract<Command, { readonly type: T }>) => (stmt: Stmt, state: State, context: Context) => Effect.Effect<Flow, ShellError> } = {
    CallExpr: (expr) => (stmt, state, context) => {
        const { dialect, tree, source } = context.script;
        const direct = concretize(
            [expr, ...stmt.redirs],
            state,
            context,
        )((scope) => {
            const [afterArgs, argExpansions] = context.expand(expr.args, scope);
            const bare = Array.isArrayEmpty(expr.args);
            const [afterAssigns, assignExpansions] = Array.mapAccum(expr.assigns, afterArgs, (from, assigning): readonly [Scope, Option.Option<Expansion>] =>
                Option.match(Option.fromNullOr(assigning.value), {
                    onNone: () => [bare && assigning.name !== null ? from.set(assigning.name.value, Binding.Known({ value: '' })) : from, Option.none()],
                    onSome: (word) => {
                        const expanded = context.script.expand(word, from);
                        const listed = assigning.array !== null || assigning.index !== null || assigning.append;
                        const bound = listed ? Binding.Unknown({ origins: HashSet.empty() }) : Expansion.binding(expanded.expansion);
                        const next = bare && assigning.name !== null ? expanded.scope.set(assigning.name.value, bound) : expanded.scope;
                        return [next, Option.some(expanded.expansion)];
                    },
                }),
            );
            const words = Array.zipWith(expr.args, argExpansions, (word, expansion) => {
                const node = Option.filter(Option.some(word), () => expansion._tag === 'Expanded' && expansion.fields.length === 1 && context.script === context.hosts.origin);
                return expansion._tag === 'Expanded' ? expansion.fields.map((field) => Arguments.word({ field, exact: expansion.exact, node })) : [];
            }).flat();
            const assigns = Array.zipWith(expr.assigns, assignExpansions, ({ name, value }, held) =>
                Option.match(held, {
                    onNone: () => [{ name: name?.value ?? '', value: Arguments.word('') }],
                    onSome: (expansion) => {
                        const node = Option.filter(Option.fromNullOr(value), () => expansion._tag === 'Expanded' && expansion.fields.length === 1 && context.script === context.hosts.origin);
                        return expansion._tag === 'Expanded' ? Array.take(expansion.fields, 1).map((field) => ({ name: name?.value ?? '', value: Arguments.word({ field, exact: expansion.exact, node }) })) : [];
                    },
                }),
            ).flat();
            const redirections = redirect(stmt, scope, context);
            const simple = new SimpleCommand({ stmt, words, assigns, redirections, scope, state: state.absorb(scope, afterAssigns), context: context.set({ stdin: supply(redirections, context.at.stdin) }) });
            const assigned = Array.zip(expr.assigns, assignExpansions).reduce((held, [assigning, expansion]) => {
                const name = assigning.name?.value ?? '';
                const listed = assigning.array !== null || assigning.index !== null || assigning.append;
                const exported = context.script.dialect.options.allexport || held.variables.get(name).exported;
                const bound = listed ? Binding.Unknown({ origins: HashSet.empty() }) : Option.match(expansion, { onNone: () => Binding.Known({ value: '' }), onSome: Expansion.binding });
                return held.assign(name, HashSet.make(bound), exported);
            }, simple.state);
            const refused = [...argExpansions, ...Array.getSomes(assignExpansions)].some(Expansion.$is('Refused'));
            const hasSubst = Array.isReadonlyArrayEmpty(simple.words) && descend(expr.assigns).some(({ node }) => node.type === 'CmdSubst');
            return Match.value({ refused, bare: Array.isReadonlyArrayEmpty(simple.words), name: Array.head(simple.words).pipe(Option.flatMap(Struct.get('text')), Option.getOrUndefined) }).pipe(
                Match.when({ refused: true }, () => Effect.succeed(Flow.of('exits', simple.state))),
                Match.when({ bare: true }, () => Effect.succeed(Flow.status(Option.some(assigned), hasSubst ? Option.some(assigned) : Option.none()))),
                Match.when({ name: Match.string }, ({ name }) =>
                    Effect.gen(function* () {
                        const own = simple.context.script.dialect.builtins.has(name);
                        const short = name.slice(name.lastIndexOf('/') + 1);
                        const usage = yield* simple.context.hosts.programs(own ? name : short);
                        const transfer = Record.get(transfers, name).pipe(
                            Option.filter(() => own),
                            Option.getOrElse(() => spawn(Option.none)),
                        );
                        const program = own ? Invocation.Program.Builtin({ name }) : Invocation.Program.External({ name: short });
                        const flows = yield* Effect.forEach(
                            simple.state.functions.get(name),
                            Option.match({
                                onNone: () => transfer(simple, simple.invoke(program, usage)),
                                onSome: ({ body, script }) => {
                                    const locals = descend([body])
                                        .flatMap(({ node }) => (node.type === 'DeclClause' && declarators.has(node.variant?.value) ? node.args : []))
                                        .flatMap((declared) => Array.fromNullishOr(declared.name?.value));
                                    const entered = simple.context.read(script, [body]).enter(Invocation.Within.Function({ name }));
                                    return simple.context.calls.has(body)
                                        ? Effect.succeed(Flow.havoc(simple.state, [simple.invoke(Invocation.Program.Unknown({ origin: Origin.Recursion() }))]))
                                        : Effect.gen(function* () {
                                              const flow = yield* perform(body, simple.state.position(pass(simple.words.slice(1))), entered);
                                              return flow.conclude((exited) => exited.restore(simple.state, locals)).prepend([simple.invoke(Invocation.Program.Function({ name }))]);
                                          });
                                },
                            }),
                        );
                        return Flow.join(flows);
                    }),
                ),
                Match.orElse(() => {
                    const invocation = simple.invoke(Invocation.Program.Unknown({ origin: Origin.Command({ name: Option.none() }) }));
                    return Effect.as(record(invocation, simple.context, Option.none()), Flow.havoc(simple.state, [invocation]));
                }),
            );
        });
        const found = expr.args.flatMap((word, at) =>
            Option.liftPredicate(word.parts, (parts) => parts.length === 1).pipe(
                Option.flatMap(Array.head),
                Option.filter((part): part is Lit => part.type === 'Lit' && !part.value.includes('\\') && !context.aliased.has(part.value)),
                Option.flatMap((part) => Option.map(dialect.alias(part.value, at === 0 && expr.assigns.length === 0), (written) => ({ name: part.value, written, start: tree.located(word.start), end: tree.located(word.end) }))),
                Option.toArray,
            ),
        );
        return Array.match(found, {
            onEmpty: () => direct,
            onNonEmpty: (items) => {
                const [rest, pieces] = Array.mapAccum(items, Math.min(tree.located(expr.start), ...stmt.redirs.map((redir) => tree.located(redir.start))), (from, item) => [item.end, `${source.slice(from, item.start)}${item.written}`]);
                return context.hosts.parse(`${pieces.join('')}${source.slice(rest, tree.body(stmt))}`, dialect).pipe(
                    Effect.matchEffect({
                        onFailure: () => direct,
                        onSuccess: (script) => run(script.tree.syntax.stmts, state, context.read(script, [], items.map(Struct.get('name')))),
                    }),
                );
            },
        });
    },
    Block:
        ({ stmts }) =>
        (_, state, context) =>
            run(stmts, state, context),
    Subshell:
        ({ stmts }) =>
        (_, state, context) =>
            Effect.map(run(stmts, state, context.enter(Invocation.Within.Subshell())), (flow) => flow.contain(state)),
    BinaryCmd: (binary) => (_, state, context) =>
        UndefinedOr.match(chains[binary.op], {
            onUndefined: Effect.fnUntraced(function* () {
                const all = [...stages(binary.x), ...stages(binary.y)];
                const pipeline = context.script.tree.located(binary.start);
                const flows = yield* Effect.forEach(all, (stage, index) => {
                    const stdin = index === 0 ? context.at.stdin : Invocation.Stdin.Piped({ pipeline, index: index - 1 });
                    return perform(stage, state, context.set({ stage: Option.some({ pipeline, index, count: all.length }), stdin }));
                });
                const last = Option.getOrElse(Array.last(flows), () => Flow.none);
                const settled = (context.script.dialect.options.lastpipe ? last : last.contain(state)).prepend(flows.slice(0, -1).flatMap(({ found }) => found));
                const failed = context.script.dialect.options.pipefail && flows.slice(0, -1).some((flow) => Option.isSome(flow.nonzero));
                return failed ? Flow.join([settled, Flow.status(Option.none(), Option.some(state))]) : settled;
            }),
            onDefined: (channel) => Effect.flatMap(run(Array.fromNullishOr(binary.x), state, context), (left) => left.branch(Record.singleton(channel, (met: State) => run(Array.fromNullishOr(binary.y), met, context)))),
        }),
    IfClause: (clause) => (stmt, state, context) =>
        Array.isArrayEmpty(clause.cond)
            ? run(clause.then, state, context)
            : Effect.flatMap(run(clause.cond, state, context), (tested) =>
                  tested.branch({
                      zero: (met) => run(clause.then, met, context),
                      nonzero: (unmet) => Option.match(Option.fromNullOr(clause.else), { onNone: () => Effect.succeed(Flow.status(Option.some(unmet), Option.none())), onSome: (other) => dispatch(other)(stmt, unmet, context) }),
                  }),
              ),
    WhileClause: (clause) => (_, state, context) =>
        iterate(state, limit(clause, state, context), (head) =>
            Effect.flatMap(run(clause.cond, head, context.loop(clause, true)), (tested) => (clause.until ? tested.route({ zero: ['nonzero'], nonzero: ['zero'] }) : tested).branch({ zero: (met) => Effect.map(run(clause.do, met, context.loop(clause, false)), cycle) })),
        ),
    ForClause: (clause) => (_, state, context) =>
        Option.match(Option.fromNullOr(clause.loop), {
            onNone: () => repeat(clause, Function.identity)(state, context),
            onSome: (iteration) =>
                Match.value(iteration).pipe(
                    Match.discriminatorsExhaustive('type')({
                        WordIter: (words) =>
                            concretize(
                                words.items,
                                state,
                                context,
                            )((scope) => {
                                const name = words.name?.value ?? '';
                                const [, expansions] = context.expand(words.items, scope);
                                const fields = expansions.flatMap((expansion) => (expansion._tag === 'Expanded' && expansion.exact ? expansion.fields.map(Struct.get('text')) : [Option.none<string>()]));
                                const origins = HashSet.fromIterable(Iterable.flatMap(expansions, (expansion) => Binding.origins(Expansion.binding(expansion))));
                                return Option.match(Array.isReadonlyArrayNonEmpty(words.items) ? Option.all(fields) : Option.none(), {
                                    onNone: () => repeat(clause, (head) => head.bind(name, Binding.Unknown({ origins })))(state, context),
                                    onSome: (given) =>
                                        Effect.map(
                                            Effect.reduce(
                                                given,
                                                () => Flow.of('zero', state),
                                                (flow, item) =>
                                                    flow.andThen(
                                                        Effect.fnUntraced(function* (next: State) {
                                                            const ran = yield* run(clause.do, next.bind(name, Binding.Known({ value: item })), context.loop(clause, false));
                                                            return ran.route({ zero: ['zero', 'continues'], continues: [] });
                                                        }),
                                                    ),
                                            ),
                                            (flow) => flow.route({ zero: ['zero', 'breaks'], nonzero: ['nonzero', 'breaks'], breaks: [] }),
                                        ),
                                });
                            }),
                        CStyleLoop: (loop) => concretize([loop], state, context)(() => repeat(clause, (head) => forget(loop, head))(state, context)),
                    }),
                ),
        }),
    RepeatClause: (clause) => (_, state, context) => concretize(Array.fromNullishOr(clause.count), state, context)(() => repeat(clause, Function.identity)(state, context)),
    CaseClause: (clause) => (_, state, context) =>
        concretize(
            [...Array.fromNullishOr(clause.word), ...clause.items.flatMap(({ patterns }) => patterns)],
            state,
            context,
        )((scope) => {
            const [, [subject]] = context.expand(Array.fromNullishOr(clause.word), scope);
            const given = Option.flatMap(Option.fromUndefinedOr(subject), Expansion.text);
            const arms = clause.items.map((item) => ({ item, verdicts: context.expand(item.patterns, scope)[1].map((pattern) => Option.flatMap(given, Expansion.matches(pattern))) }));
            return Effect.map(
                Effect.reduce(
                    arms,
                    () => ({ unmatched: Option.some(state), falling: Option.none<State>(), collected: Array.empty<Flow>() }),
                    ({ unmatched, falling, collected }, { item, verdicts }) => {
                        const matched = Option.filter(unmatched, () => !verdicts.every(Option.contains(false)));
                        const reaching = reached.combine(matched, falling);
                        const remaining = Option.filter(unmatched, () => !verdicts.some(Option.contains(true)));
                        const resumes = item.op === CaseOperator.Resume || item.op === CaseOperator.ResumeKorn;
                        const falls = item.op === CaseOperator.Fallthrough;
                        return Option.match(reaching, {
                            onNone: () => Effect.succeed({ unmatched, falling: Option.none<State>(), collected }),
                            onSome: (next) =>
                                Effect.map(run(item.stmts, next, context), (flow) => {
                                    const exited = reached.combine(flow.zero, flow.nonzero);
                                    const nextUnmatched = resumes ? reached.combine(remaining, exited) : remaining;
                                    const nextFalling = falls ? exited : Option.none<State>();
                                    const kept = falls || resumes ? flow.route({ zero: [], nonzero: [] }) : flow;
                                    return { unmatched: nextUnmatched, falling: nextFalling, collected: [...collected, kept] };
                                }),
                        });
                    },
                ),
                ({ unmatched, falling, collected }) => Flow.join([...collected, Flow.status(reached.combine(unmatched, falling), Option.none())]),
            );
        }),
    FuncDecl: (declared) => (stmt, state, context) => {
        const names = [...Array.fromNullishOr(declared.name), ...declared.names].map(({ value }) => value);
        return Effect.succeed(Flow.status(Option.some(state.define(names, declared.body ?? stmt, context.script)), Option.none()));
    },
    DeclClause: (clause) => (stmt, state, context) =>
        concretize(
            [clause, ...stmt.redirs],
            state,
            context,
        )((scope) => {
            const exports = clause.variant?.value === 'export' || clause.args.some(({ name, value }) => name === null && value?.parts[0]?.type === 'Lit' && /^-[^-]*x/u.test(value.parts[0].value));
            const dynamic = clause.args.some(({ name, value }) => name === null && value !== null && !(value.parts[0]?.type === 'Lit' && /^[-+]/u.test(value.parts[0].value)));
            const next = clause.args.reduce(
                (held, declared) =>
                    Option.match(Option.fromNullOr(declared.name), {
                        onNone: () => held,
                        onSome: ({ value }) => {
                            const complex = declared.naked || declared.array !== null || declared.append || declared.index !== null;
                            const [, [expansion]] = context.expand(complex ? [] : Array.fromNullishOr(declared.value), scope);
                            const assigned = UndefinedOr.match(expansion, { onUndefined: () => Binding.Unknown({ origins: HashSet.empty() }), onDefined: Expansion.binding });
                            return held.assign(value, HashSet.make(declared.naked ? held.variables.get(value).binding : assigned), exports || held.variables.get(value).exported);
                        },
                    }),
                dynamic ? state.havoc() : state,
            );
            const simple = new SimpleCommand({ stmt, words: [], assigns: [], redirections: redirect(stmt, scope, context), scope, state, context });
            return Effect.succeed(Flow.status(Option.some(next), Option.none(), [simple.invoke(Invocation.Program.Builtin({ name: clause.variant?.value ?? '' }))]));
        }),
    ArithmCmd: (clause) => (_, state, context) => concretize([clause], state, context)(() => Effect.succeed(Flow.status(Option.some(forget(clause, state)), Option.some(forget(clause, state))))),
    LetClause: (clause) => (_, state, context) => concretize([clause], state, context)(() => Effect.succeed(Flow.status(Option.some(forget(clause, state)), Option.some(forget(clause, state))))),
    TestClause: (clause) => (_, state, context) => concretize([clause], state, context)(() => Effect.succeed(Flow.status(Option.some(state), Option.some(state)))),
    TimeClause: (clause) => (_, state, context) => run(Array.fromNullishOr(clause.stmt), state, context),
    TestDecl: (clause) => (_, state, context) => run(Array.fromNullishOr(clause.body), state, context),
    CoprocClause: (clause) => (_, state, context) => Effect.map(run(Array.fromNullishOr(clause.stmt), state, context.set({ background: true })), (flow) => Flow.status(Option.some(state), Option.none(), flow.found)),
    TryClause: (clause) => (_, state, context) => {
        const tried = run(clause.try?.stmts ?? [], state, context);
        return Array.match(clause.always?.stmts ?? [], {
            onEmpty: () => tried,
            onNonEmpty: (always) =>
                Effect.flatMap(tried, (flow) =>
                    Option.match(reached.combineAll([flow.zero, flow.nonzero, flow.breaks, flow.continues, flow.returns, flow.exits]), {
                        onNone: () => Effect.succeed(flow),
                        onSome: (next) => Effect.map(run(always, next, context), (after) => Flow.join([flow.route({ zero: [], nonzero: [] }), after]).prepend(flow.found)),
                    }),
                ),
        });
    },
};
const dispatch = Match.type<Command>().pipe(Match.discriminatorsExhaustive('type')(forms));
const analyze = Object.assign(
    Effect.fnUntraced(function* (script: Script, hosts: Hosts): Effect.fn.Return<readonly Invocation[], ShellError> {
        const files = yield* Ref.make(HashMap.empty<string, Option.Option<string>>());
        const at = { within: [], stage: Option.none(), stdin: Invocation.Stdin.Inherited(), background: false, repeated: Option.none() };
        const context = new Context({ hosts: { ...hosts, origin: script, files }, script, remote: Option.none(), visited: HashSet.make([Option.none(), script.source] as const), aliased: new Set(), calls: new Set(), at });
        return Array.dedupe((yield* run(script.tree.syntax.stmts, State.start(script.scope, script.dialect), context)).found);
    }),
    { Reading },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { analyze };
