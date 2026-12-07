import { Array, Boolean, type Cause, Combiner, Data, Effect, Equal, Function, HashMap, HashSet, Iterable, Match, Option, Predicate, Record, Ref, Stream, String, Struct } from 'effect';
import { BinCmdOperator, type CallExpr, CaseOperator, type Command, type Lit, type Node, RedirOperator, type Stmt, walk, type Word } from 'sh-syntax';
import { Arguments } from '#/analysis/arguments';
import { Invocation } from '#/analysis/invocation';
import { State } from '#/analysis/state';
import type { ShellError } from '#/error';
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
type Place = Invocation['place'];
type Program = Invocation['program'];
type Within = Invocation['within'][number];
type Stdin = Invocation['stdin'];
type Redirection = Invocation['redirections'][number];
type Channel = keyof typeof channels;
type Form = (stmt: Stmt, state: State, context: Context) => Effect.Effect<Flow, ShellError>;
type Transfer = (simple: SimpleCommand, invocation: Invocation) => Effect.Effect<Flow, ShellError>;
interface Visit {
    readonly node: Node;
    readonly parent: Node | null;
    readonly prop: string | null;
}
interface Hosts {
    readonly parse: (source: string, dialect: Script['dialect']) => Effect.Effect<Script, ShellError>;
    readonly probe: (shell: string, environment: Record.ReadonlyRecord<string, string>) => Effect.Effect<Option.Option<Script['dialect']>>;
    readonly read: (path: string) => Effect.Effect<Option.Option<string>, Cause.NoSuchElementError>;
    readonly directory: (path: string) => Effect.Effect<boolean>;
    readonly programs: (program: string) => Effect.Effect<Option.Option<Usage>, ShellError>;
}
interface Body {
    readonly source: Effect.Effect<Option.Option<string>>;
    readonly shell: boolean;
    readonly zero: Option.Option<CommandWord>;
    readonly operands: readonly CommandWord[];
    readonly frames: readonly Within[];
    readonly stdin: Stdin;
}

interface FlowFields {
    readonly zero: Option.Option<State>;
    readonly nonzero: Option.Option<State>;
    readonly breaks: Option.Option<State>;
    readonly continues: Option.Option<State>;
    readonly returns: Option.Option<State>;
    readonly exits: Option.Option<State>;
    readonly found: readonly Invocation[];
}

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

const Place = Data.taggedEnum<Place>();
const Program = Data.taggedEnum<Program>();
const Within = Data.taggedEnum<Within>();
const Stdin = Data.taggedEnum<Stdin>();
const reached = Option.makeReducer(Combiner.make((self: State, that: State) => self.join(that)));
const channels = Struct.Record(['zero', 'nonzero', 'breaks', 'continues', 'returns', 'exits'], reached);
const flowReducer = Struct.makeReducer({ ...channels, found: Array.getReadonlyReducerConcat<Invocation>() });

class Flow extends Data.Class<FlowFields> {
    static readonly none = new Flow(flowReducer.initialValue);

    static of(channel: Channel, state: State, found: readonly Invocation[] = []): Flow {
        return new Flow({ ...flowReducer.initialValue, [channel]: Option.some(state), found });
    }

    static status(zero: Option.Option<State>, nonzero: Option.Option<State>, found: readonly Invocation[] = []): Flow {
        return new Flow({ ...flowReducer.initialValue, zero: Option.map(zero, (state) => state.bind(status, Binding.Known({ value: '0' }))), nonzero: Option.map(nonzero, (state) => state.bind(status, Binding.Unknown({ origins: HashSet.empty() }))), found });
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
        return new Flow({ ...routed, zero: Option.map(routed.zero, (state) => state.bind(status, Binding.Known({ value: '0' }))), nonzero: Option.map(routed.nonzero, (state) => state.bind(status, Binding.Unknown({ origins: HashSet.empty() }))) });
    }

    negate(): Flow {
        const swapped = this.route({ zero: ['nonzero'], nonzero: ['zero'] });
        return new Flow({ ...swapped, zero: Option.map(swapped.zero, (state) => state.bind(status, Binding.Known({ value: '0' }))), nonzero: Option.map(swapped.nonzero, (state) => state.bind(status, Binding.Unknown({ origins: HashSet.empty() }))) });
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

    enter(...frames: readonly Within[]): Context {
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
        return held._tag === 'Known' && local ? Field.known(held.value) : Field.unknown(Origin.Variable({ name: 'PWD', origins: held._tag === 'Unknown' && local ? held.origins : HashSet.empty() }));
    }

    expand(words: readonly Word[], scope: Scope): readonly [Scope, readonly Expansion[]] {
        return Array.mapAccum(words, scope, (from, word) => {
            const { expansion, scope: to } = this.script.expand(word, from);
            return [to, expansion];
        });
    }

    // --- [FILES]

    load(file: string, missing: Option.Option<string> = Option.none()): Effect.Effect<Option.Option<string>> {
        const { files, read } = this.hosts;
        return Effect.gen(function* () {
            const cached = HashMap.get(yield* Ref.get(files), file);
            return yield* Option.match(cached, {
                onSome: Effect.succeed,
                onNone: () => Effect.catchTag(read(file), 'NoSuchElementError', () => Effect.succeed(missing)),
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
        return Option.all(this.words.slice(1).map(({ text: written }) => written));
    }

    invoke(program: Program, usage: Option.Option<Usage> = Option.none()): Invocation {
        const { context, stmt, words, assigns, redirections } = this;
        const [cwd, { source, tree }] = [context.cwd(this.scope), context.script];
        const args = Arguments.parse(usage, words, cwd);
        const opaque = Program.$match(program, { Function: () => false, Builtin: () => args.opaque && Option.isSome(usage), External: () => args.opaque, Unknown: () => true });
        const place = Option.match(context.remote, { onNone: () => Place.Local({ cwd }), onSome: (host) => Place.Remote({ host }) });
        const node = Option.liftPredicate(stmt, () => context.script === context.hosts.origin);
        return new Invocation({ program, source, start: tree.located(stmt.start), end: tree.located(stmt.end), words, node, assigns, arguments: args, redirections, opaque, inner: [], place, ...context.at });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TRAVERSAL]

const descend = (nodes: readonly Node[]): readonly Visit[] => {
    const visits: Visit[] = [];
    walk(nodes, (node, parent, prop) => {
        visits.push({ node, parent, prop });
        return node.type !== 'CmdSubst' && node.type !== 'ProcSubst';
    });
    return visits;
};
const lex = ({ node, parent, prop }: Visit): readonly string[] =>
    node.type === 'Word' && (arithmetic.has(parent?.type) || subscripts.has(prop)) ? node.parts.flatMap((part) => (part.type === 'DblQuoted' ? part.parts : [part])).flatMap((part) => (part.type === 'Lit' || part.type === 'SglQuoted' ? (part.value.match(identifier) ?? []) : [])) : [];
const mention = (nodes: readonly Node[]) => {
    const visits = descend(nodes);
    return {
        names: [...specials, ...visits.flatMap((held) => (held.node.type === 'ParamExp' ? Array.fromNullishOr(held.node.param?.value) : lex(held)))],
        bodies: visits.flatMap(({ node }) => (node.type === 'CmdSubst' || node.type === 'ProcSubst' ? [node] : [])),
    };
};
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
const stdinOf = (redirection: Redirection): Stdin => {
    const [copied, unknown] = [redirection.modes.includes('duplicate'), Field.unknown(Origin.Unsupported())];
    const path = Option.getOrElse(redirection.target, () => unknown);
    return Match.value({ fed: redirection.modes.includes('feed'), closed: Option.contains(path.text, copied ? '-' : '/dev/null') }).pipe(
        Match.when({ fed: true }, () => Stdin.Text({ text: redirection.text })),
        Match.when({ closed: true }, () => Stdin.Closed()),
        Match.orElse(() => Stdin.File({ path: copied ? unknown : path })),
    );
};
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
const supply = (redirections: readonly Redirection[], inherited: Stdin): Stdin =>
    Option.match(
        Array.findLast(redirections, (redirection) => opens(redirection, '0', 'read', 'feed', 'duplicate')),
        { onNone: () => inherited, onSome: stdinOf },
    );
const echo = (words: readonly string[]): Option.Option<string> => {
    const bare = words[0] === '-n';
    const shown = bare ? words.slice(1) : words;
    return Option.liftPredicate(`${shown.join(' ')}${bare ? '' : '\n'}`, () => !shown.some((word) => word.includes('\\')) && !Option.exists(Array.head(shown), (word) => word.startsWith('-')));
};
const printf = ([format = '', ...args]: readonly string[]): Option.Option<string> => {
    const tokens = format.split(/(?<token>%%|%s|\\[\\nt])/u);
    const slots = tokens.filter((token) => token === '%s').length;
    const rounds = slots === 0 ? 1 : Math.max(1, Math.ceil(args.length / slots));
    const printed = Array.makeBy(rounds, (round) => Array.mapAccum(tokens, round * slots, (at, token) => (token === '%s' ? [at + 1, args[at] ?? ''] : [at, escapes[token] ?? token]))[1].join(''));
    return Option.liftPredicate(printed.join(''), () => !format.startsWith('-') && tokens.every((token, at) => at % 2 === 1 || !/[%\\]/u.test(token)));
};
const record = (invocation: Invocation, context: Context, printed: Option.Option<string>): Effect.Effect<void> =>
    Option.match(context.remote, {
        onSome: () => Effect.void,
        onNone: () => {
            const { arguments: args, redirections, stdin } = invocation;
            const copies = args.flags.length === 0 && Option.exists(args.input, ({ roles }) => roles.includes('copy'));
            const copied = Option.filter(stdin._tag === 'Text' ? stdin.text : Option.none<string>(), () => copies);
            const output = Option.orElse(printed, () => copied);
            const redirected = redirections.flatMap((redirection) => (redirection.modes.includes('write') ? [{ target: redirection.target, written: Option.filter(output, () => opens(redirection, '1', 'print')), append: redirection.modes.includes('append') }] : []));
            const targets = [...args.effects.writes.map((field) => ({ target: Option.some(field), written: copied, append: false })), ...redirected];
            const files = targets.flatMap(({ target, written, append }) =>
                Option.flatMap(target, (field) => field.text)
                    .pipe(Option.toArray)
                    .map((file) => ({ file, written, append })),
            );
            return Effect.forEach(files, ({ file, written, append }) => context.store(file, written, append), { discard: true });
        },
    });

// --- [EXECUTION]

const iterate = (entry: State, thresholds: ReadonlySet<string>, round: (head: State) => Effect.Effect<Flow, ShellError>): Effect.Effect<Flow, ShellError> =>
    Stream.paginate(entry, (head) =>
        Effect.map(round(head), (flow) => {
            const wider = head.widen(Option.match(flow.continues, { onNone: () => head, onSome: (again) => head.join(again) }), thresholds);
            return [[flow], Option.liftPredicate(wider, () => !Equal.equals(wider, head))] as const;
        }),
    ).pipe(
        Stream.runFold(
            () => Flow.none,
            (seen, flow) => flow.prepend(seen.found),
        ),
        Effect.map((flow) => flow.route({ zero: ['zero', 'breaks'], nonzero: ['nonzero', 'breaks'], breaks: [], continues: [] })),
    );
const cycle = (flow: Flow): Flow => flow.route({ continues: ['continues', 'zero', 'nonzero'], zero: [], nonzero: [] });
const repeat = (clause: Extract<Command, { readonly do: readonly Stmt[] }>, state: State, context: Context, enter: (head: State) => State): Effect.Effect<Flow, ShellError> =>
    iterate(enter(state), limit(clause, state, context), (head) => Effect.map(run(clause.do, enter(head), context.loop(clause, false)), (flow) => Flow.join([Flow.of('zero', head), cycle(flow)])));
const concretize = Effect.fnUntraced(function* (nodes: readonly Node[], state: State, context: Context, each: (scope: Scope) => Effect.Effect<Flow, ShellError>): Effect.fn.Return<Flow, ShellError> {
    const { names, bodies } = mention(nodes);
    const flows = yield* Effect.forEach(bodies, (body) => run(body.stmts, state, context.enter(Within.Substitution()).set({ stage: Option.none() })));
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
    const detached = stmt.background ? context.set({ background: true, stdin: Stdin.Closed() }) : context;
    const finish = (flow: Flow) => {
        const ran = stmt.background ? Flow.status(Option.some(state), Option.none(), flow.found) : flow;
        return stmt.negated ? ran.negate() : ran;
    };
    return Option.match(Option.fromNullOr(stmt.cmd), {
        onNone: () =>
            Boolean.match(Array.isArrayNonEmpty(stmt.redirs), {
                onFalse: () => Flow.status(Option.some(state), Option.none()).pipe(finish, Effect.succeed),
                onTrue: () =>
                    Effect.map(
                        concretize(stmt.redirs, state, detached, () => Effect.succeed(Flow.status(Option.some(state), Option.none()))),
                        finish,
                    ),
            }),
        onSome: (cmd) =>
            Effect.map(
                Boolean.match(cmd.type !== 'CallExpr' && Array.isArrayNonEmpty(stmt.redirs), {
                    onTrue: () => concretize(stmt.redirs, state, detached, (scope) => dispatch(cmd)(stmt, state, detached.set({ stdin: supply(redirect(stmt, scope, detached), detached.at.stdin) }))),
                    onFalse: () => dispatch(cmd)(stmt, state, detached),
                }),
                finish,
            ),
    });
};
const pipe = Effect.fnUntraced(function* (binary: Extract<Command, { readonly type: 'BinaryCmd' }>, state: State, context: Context) {
    const stages = (stmt: Stmt | null): readonly Stmt[] => (stmt?.cmd?.type === 'BinaryCmd' && pipes.has(stmt.cmd.op) && !stmt.negated ? [...stages(stmt.cmd.x), ...stages(stmt.cmd.y)] : Array.fromNullishOr(stmt));
    const [all, pipeline] = [[...stages(binary.x), ...stages(binary.y)], context.script.tree.located(binary.start)];
    const flows = yield* Effect.forEach(all, (stage, index) => {
        const stdin = index === 0 ? context.at.stdin : Stdin.Piped({ pipeline, index: index - 1 });
        return perform(stage, state, context.set({ stage: Option.some({ pipeline, index, count: all.length }), stdin }));
    });
    const last = Option.getOrElse(Array.last(flows), () => Flow.none);
    const settled = (context.script.dialect.options.lastpipe ? last : last.contain(state)).prepend(flows.slice(0, -1).flatMap(({ found }) => found));
    const failed = context.script.dialect.options.pipefail && flows.slice(0, -1).some((flow) => Option.isSome(flow.nonzero));
    return failed ? Flow.join([settled, Flow.status(Option.none(), Option.some(state))]) : settled;
});
const unalias = (expr: CallExpr, stmt: Stmt, context: Context): Option.Option<{ readonly source: string; readonly names: readonly string[] }> => {
    const { dialect, tree, source } = context.script;
    const found = expr.args.flatMap((word, at) =>
        Option.liftPredicate(word.parts, (parts) => parts.length === 1).pipe(
            Option.flatMap(Array.head),
            Option.filter((part): part is Lit => part.type === 'Lit' && !part.value.includes('\\') && !context.aliased.has(part.value)),
            Option.flatMap((part) =>
                Option.map(dialect.alias(part.value, at === 0 && expr.assigns.length === 0), (written) => ({
                    name: part.value,
                    written,
                    start: tree.located(word.start),
                    end: tree.located(word.end),
                })),
            ),
            Option.toArray,
        ),
    );
    return Array.match(found, {
        onEmpty: Option.none,
        onNonEmpty: (items) => {
            const start = Math.min(tree.located(expr.start), ...stmt.redirs.map((redir) => tree.located(redir.start)));
            const [rest, pieces] = Array.mapAccum(items, start, (from, { written, start: low, end }) => [end, `${source.slice(from, low)}${written}`]);
            return Option.some({ source: `${pieces.join('')}${source.slice(rest, tree.body(stmt))}`, names: items.map(({ name }) => name) });
        },
    });
};
const embed = (invocation: Invocation, remote: Context['remote'], context: Context): readonly Body[] => {
    const { arguments: args, stdin } = invocation;
    const fed = stdin._tag === 'Text' ? { source: Effect.succeed(stdin.text), stdin: Stdin.Text({ text: Option.none() }) } : { source: Effect.succeedNone, stdin };
    return [
        ...args.scripts.map((script) => ({ ...script, source: Effect.succeed(script.text), frames: [], stdin })),
        ...args.files.flatMap((file) => (file.shell ? [{ ...file, source: context.fetch(file.path, remote), frames: Option.toArray(file.path.text).map((path) => Within.File({ path })), stdin }] : [])),
        ...Option.toArray(args.input).flatMap(({ roles }) => (roles.includes('script') || roles.includes('shell') ? [{ ...fed, shell: roles.includes('shell'), zero: Option.none(), operands: args.operands.map(({ word }) => word), frames: [] }] : [])),
    ];
};
const invokeNested = (simple: SimpleCommand, words: readonly CommandWord[], scope: Scope, state: State, context: Context): Effect.Effect<Invocation, ShellError> => {
    const listed = new SimpleCommand({ ...simple, words, assigns: [], scope, state, context });
    const program = Option.flatMap(Array.head(words), ({ text: written }) => written).pipe(Option.map((written) => written.slice(written.lastIndexOf('/') + 1)));
    return Option.match(program, {
        onNone: () => Effect.succeed(listed.invoke(Program.Unknown({ origin: Origin.Command({ name: Option.none() }) }))),
        onSome: (short) => Effect.flatMap(context.hosts.programs(short), (usage) => nest(listed, listed.invoke(Program.External({ name: short }), usage))),
    });
};
const nest = Effect.fnUntraced(function* (simple: SimpleCommand, invocation: Invocation): Effect.fn.Return<Invocation, ShellError> {
    const { arguments: args, stdin } = invocation;
    const { context } = simple;
    const name = Option.getOrElse(invocation.name, () => '');
    const entered = Option.map(Array.last(args.collect('directory').flatMap(({ words }) => words)), ({ field }) => field.resolve(context.cwd(simple.scope)).text);
    const pwd = Option.map(entered, Binding.from);
    const [scope, state] = Option.match(pwd, { onNone: () => [simple.scope, simple.state] as const, onSome: (binding) => [simple.scope.set('PWD', binding), simple.state.bind('PWD', binding)] as const });
    const assignedEnv = simple.assigns.reduce((held, { name: assigned, value }) => held.assign(assigned, HashSet.make(value.binding), true), state);
    const unsetEnv = args
        .collect('unset')
        .flatMap(({ words }) => Array.getSomes(words.map(({ text }) => text)))
        .reduce((held, key) => held.bind(key, Binding.Unset()), assignedEnv);
    const environment = args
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
    const inside = context.enter(Within.Wrapper({ name })).set({ stage: Option.none(), background: false });
    const consumed = Option.exists(args.input, ({ roles }) => roles.includes('command'));
    const commandContext = inside.set({ stdin: consumed ? Stdin.Closed() : stdin });
    const commands = yield* Effect.forEach(args.commands, (words) => invokeNested(simple, words, scope, environment, commandContext));
    const remote = Option.map(args.host, Struct.get('field')).pipe(Option.orElse(() => context.remote));
    const shell = Option.flatMap(Array.head(invocation.words), ({ text: written }) => written).pipe(Option.getOrElse(() => name));
    const inner = yield* Effect.forEach(
        embed(invocation, remote, context),
        Effect.fnUntraced(function* (body) {
            const probed = Option.isSome(remote) ? Option.some(Dialect.posix('sh', {})) : yield* context.hosts.probe(body.shell ? shell : 'sh', context.script.dialect.environment);
            const source = yield* Option.filter(yield* body.source, (written) => !context.saw(remote, written)).pipe(Effect.fromOption);
            const script = yield* Effect.fromOption(yield* Effect.option(context.hosts.parse(source, yield* Effect.fromOption(probed))));
            const zero = Option.flatMap(body.zero, ({ text: written }) => written).pipe(Option.getOrElse(() => script.dialect.binary));
            const start = Option.isSome(remote) ? new State({ ...environment.havoc(), positional: Option.some([]), name: 'sh' }) : environment.enter(script.scope, script.dialect, pass(body.operands), zero);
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
const call = (simple: SimpleCommand, name: string, { body, script }: { readonly body: Stmt; readonly script: Script }): Effect.Effect<Flow, ShellError> => {
    const { context, state } = simple;
    const locals = descend([body]).flatMap(({ node }) => (node.type === 'DeclClause' && declarators.has(node.variant?.value) ? node.args.flatMap((declared) => Array.fromNullishOr(declared.name?.value)) : []));
    const entered = context.read(script, [body]).enter(Within.Function({ name }));
    return context.calls.has(body)
        ? Effect.succeed(Flow.havoc(state, [simple.invoke(Program.Unknown({ origin: Origin.Recursion() }))]))
        : Effect.map(perform(body, state.position(pass(simple.words.slice(1))), entered), (flow) => flow.conclude((after) => after.restore(state, locals)).prepend([simple.invoke(Program.Function({ name }))]));
};
const resolve = Effect.fnUntraced(function* (simple: SimpleCommand, name: string): Effect.fn.Return<Flow, ShellError> {
    const [own, short] = [simple.context.script.dialect.builtins.has(name), name.slice(name.lastIndexOf('/') + 1)];
    const usage = yield* simple.context.hosts.programs(own ? name : short);
    const transfer = Option.getOrElse(
        Option.filter(Record.get(transfers, name), () => own),
        () => spawn(Option.none),
    );
    const program = own ? Program.Builtin({ name }) : Program.External({ name: short });
    const flows = yield* Effect.forEach(
        simple.state.functions.get(name),
        Option.match({
            onNone: () => transfer(simple, simple.invoke(program, usage)),
            onSome: (callee) => call(simple, name, callee),
        }),
    );
    return Flow.join(flows);
});
const execute = (expr: CallExpr, stmt: Stmt, state: State, scope: Scope, context: Context): Effect.Effect<Flow, ShellError> => {
    const [afterArgs, argExpansions] = context.expand(expr.args, scope);
    const bare = Array.isArrayEmpty(expr.args);
    const [after, assignExpansions] = Array.mapAccum(expr.assigns, afterArgs, (from, assigning): readonly [Scope, Option.Option<Expansion>] =>
        Option.match(Option.fromNullOr(assigning.value), {
            onNone: () => [bare && assigning.name !== null ? from.set(assigning.name.value, Binding.Known({ value: '' })) : from, Option.none()],
            onSome: (word) => {
                const { expansion, scope: to } = context.script.expand(word, from);
                const listed = assigning.array !== null || assigning.index !== null || assigning.append;
                const next = bare && assigning.name !== null ? to.set(assigning.name.value, listed ? Binding.Unknown({ origins: HashSet.empty() }) : Expansion.binding(expansion)) : to;
                return [next, Option.some(expansion)];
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
    const simple = new SimpleCommand({ stmt, words, assigns, redirections, scope, state: state.absorb(scope, after), context: context.set({ stdin: supply(redirections, context.at.stdin) }) });
    const assigned = Array.zip(expr.assigns, assignExpansions).reduce((held, [assigning, expansion]) => {
        const [name, listed] = [assigning.name?.value ?? '', assigning.array !== null || assigning.index !== null || assigning.append];
        const exported = context.script.dialect.options.allexport || held.variables.get(name).exported;
        const bound = listed ? Binding.Unknown({ origins: HashSet.empty() }) : Option.match(expansion, { onNone: () => Binding.Known({ value: '' }), onSome: Expansion.binding });
        return held.assign(name, HashSet.make(bound), exported);
    }, simple.state);
    const name = Option.flatMap(Array.head(simple.words), ({ text: written }) => written);
    const refused = [...argExpansions, ...Array.getSomes(assignExpansions)].some(Expansion.$is('Refused'));
    const hasSubst = Array.isReadonlyArrayEmpty(simple.words) && descend(expr.assigns).some(({ node }) => node.type === 'CmdSubst');
    return Match.value({ refused, bare: Array.isReadonlyArrayEmpty(simple.words), name: Option.getOrUndefined(name) }).pipe(
        Match.when({ refused: true }, () => Effect.succeed(Flow.of('exits', simple.state))),
        Match.when({ bare: true }, () => Effect.succeed(Flow.status(Option.some(assigned), hasSubst ? Option.some(assigned) : Option.none()))),
        Match.when({ name: Match.string }, ({ name: program }) => resolve(simple, program)),
        Match.orElse(() => {
            const invocation = simple.invoke(Program.Unknown({ origin: Origin.Command({ name: Option.none() }) }));
            return Effect.as(record(invocation, simple.context, Option.none()), Flow.havoc(simple.state, [invocation]));
        }),
    );
};
const declare = (clause: Extract<Command, { readonly type: 'DeclClause' }>, simple: SimpleCommand): Flow => {
    const exports = clause.variant?.value === 'export' || clause.args.some(({ name, value }) => name === null && value?.parts[0]?.type === 'Lit' && /^-[^-]*x/u.test(value.parts[0].value));
    const dynamic = clause.args.some(({ name, value }) => name === null && value !== null && !(value.parts[0]?.type === 'Lit' && /^[-+]/u.test(value.parts[0].value)));
    const next = clause.args.reduce(
        (held, declared) =>
            Option.match(Option.fromNullOr(declared.name), {
                onNone: () => held,
                onSome: ({ value: name }) => {
                    const complex = declared.naked || declared.array !== null || declared.append || declared.index !== null;
                    const [, [expansion]] = simple.context.expand(complex ? [] : Array.fromNullishOr(declared.value), simple.scope);
                    const assigned = Option.match(Option.fromUndefinedOr(expansion), { onNone: () => Binding.Unknown({ origins: HashSet.empty() }), onSome: Expansion.binding });
                    return held.assign(name, HashSet.make(declared.naked ? held.variables.get(name).binding : assigned), exports || held.variables.get(name).exported);
                },
            }),
        dynamic ? simple.state.havoc() : simple.state,
    );
    return Flow.status(Option.some(next), Option.none(), [simple.invoke(Program.Builtin({ name: clause.variant?.value ?? '' }))]);
};
const enumerate = (clause: Extract<Command, { readonly type: 'ForClause' }>, items: readonly Word[], name: string, state: State, scope: Scope, context: Context): Effect.Effect<Flow, ShellError> => {
    const [, expansions] = context.expand(items, scope);
    const fields = expansions.flatMap((expansion) => (expansion._tag === 'Expanded' && expansion.exact ? expansion.fields.map((field) => field.text) : [Option.none<string>()]));
    const origins = HashSet.fromIterable(Iterable.flatMap(expansions, (expansion) => Binding.origins(Expansion.binding(expansion))));
    const unroll = (given: readonly string[]) =>
        Effect.reduce(
            given,
            () => Flow.of('zero', state),
            (flow, item) => flow.andThen((next) => Effect.map(run(clause.do, next.bind(name, Binding.Known({ value: item })), context.loop(clause, false)), (ran) => ran.route({ zero: ['zero', 'continues'], continues: [] }))),
        );
    return Option.match(Array.isReadonlyArrayNonEmpty(items) ? Option.all(fields) : Option.none(), {
        onNone: () => repeat(clause, state, context, (head) => head.bind(name, Binding.Unknown({ origins }))),
        onSome: (given) => Effect.map(unroll(given), (flow) => flow.route({ zero: ['zero', 'breaks'], nonzero: ['nonzero', 'breaks'], breaks: [] })),
    });
};
const select = (clause: Extract<Command, { readonly type: 'CaseClause' }>, state: State, scope: Scope, context: Context): Effect.Effect<Flow, ShellError> => {
    const [, [subject]] = context.expand(Array.fromNullishOr(clause.word), scope);
    const given = Option.flatMap(Option.fromUndefinedOr(subject), Expansion.text);
    const arms = clause.items.map((item) => ({ item, verdicts: context.expand(item.patterns, scope)[1].map((pattern) => Option.flatMap(given, (written) => Expansion.matches(pattern, written))) }));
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
};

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
    return Effect.map(present, (entered) =>
        Flow.status(
            Option.some(state.bind('OLDPWD', scope.get('PWD')).bind('PWD', pwd)),
            Option.liftPredicate(state, () => !entered),
            [invocation],
        ),
    );
};
const shift = ({ state, operands }: SimpleCommand) => {
    const places = Option.map(operands, ([written = '1']) => Number(written)).pipe(Option.filter((count) => Number.isSafeInteger(count) && count >= 0));
    return Option.some(state.position(Option.flatMap(state.positional, (held) => Option.map(places, (dropped) => held.slice(dropped)))));
};
const include: Transfer = Effect.fnUntraced(
    function* (simple, invocation) {
        const { context, state } = simple;
        const file = yield* Effect.fromOption(Array.head(invocation.arguments.files));
        const path = yield* Effect.fromOption(file.path.text);
        const source = yield* Option.filter(yield* context.fetch(file.path, context.remote), (written) => !context.saw(context.remote, written)).pipe(Effect.fromOption);
        const script = yield* Effect.fromOption(yield* Effect.option(context.hosts.parse(source, context.script.dialect)));
        const given = Array.isReadonlyArrayNonEmpty(file.operands);
        const flow = yield* run(script.tree.syntax.stmts, given ? state.position(pass(file.operands)) : state, context.open(script, context.remote).enter(Within.File({ path })));
        return flow.conclude((after) => (given ? after.position(state.positional) : after)).prepend([invocation]);
    },
    (effect, simple, invocation) => Effect.catchTag(effect, 'NoSuchElementError', () => Effect.succeed(Flow.havoc(simple.state, [new Invocation({ ...invocation, opaque: true })]))),
);
const evaluate: Transfer = Effect.fnUntraced(function* (simple, invocation) {
    const { context, state } = simple;
    const raw = Option.map(simple.operands, (given) => (given[0] === '--' ? given.slice(1) : given).join(' '));
    const fresh = Option.filter(raw, (source) => !context.saw(context.remote, source));
    const parsed = yield* Option.match(fresh, {
        onNone: () => Effect.succeedNone,
        onSome: (source) => Effect.option(context.hosts.parse(source, context.script.dialect)),
    });
    return yield* Option.match(parsed, {
        onNone: () => Effect.succeed(Flow.havoc(state, [invocation, new SimpleCommand({ ...simple, words: [], assigns: [] }).invoke(Program.Unknown({ origin: Origin.Script() }))])),
        onSome: (script) => Effect.map(run(script.tree.syntax.stmts, state, context.open(script, context.remote).enter(Within.Eval())), (flow) => flow.prepend([invocation])),
    });
});
const stray = end(({ state }) => Option.some(state.bind('PWD', Binding.Unknown({ origins: HashSet.empty() }))), keep);
const printFormatted: Transfer = (simple, invocation) =>
    Array.match(
        invocation.arguments.collect('variable').flatMap(({ words }) => words),
        {
            onEmpty: () => spawn(printf)(simple, invocation),
            onNonEmpty: (targets) => {
                const named = Option.all(targets.map(({ text }) => text));
                const next = Option.match(named, {
                    onNone: () => simple.state.havoc(),
                    onSome: (names) => names.reduce((held, name) => held.bind(name, Binding.Unknown({ origins: HashSet.empty() })), simple.state),
                });
                return Effect.succeed(Flow.status(Option.some(next), Option.some(next), [invocation]));
            },
        },
    );
const setPosition: Transfer = (simple, invocation) => {
    const updated = Array.isReadonlyArrayNonEmpty(invocation.rest) ? simple.state.position(pass(invocation.rest)) : simple.state;
    return Effect.succeed(Flow.status(Option.some(updated), Option.some(simple.state), [invocation]));
};
const unsetNames: Transfer = (simple, invocation) =>
    Boolean.match(invocation.has('-f') && !invocation.has('-v'), {
        onTrue: () => Effect.succeed(Flow.status(Option.some(simple.state), Option.some(simple.state), [invocation])),
        onFalse: () =>
            end(
                assign((given) => given.filter((operand) => !operand.startsWith('-')), Binding.Unset()),
                keep,
            )(simple, invocation),
    });
const delegate: Transfer = (simple, invocation) => {
    const [words = []] = invocation.arguments.commands;
    const name = Option.flatMap(Array.head(words), ({ text: written }) => written);
    const transfer = Option.filter(name, (held) => simple.context.script.dialect.builtins.has(held)).pipe(Option.flatMap((held) => Record.get(transfers, held)));
    return Option.match(Option.all([name, transfer]), {
        onNone: () => spawn(Option.none)(simple, invocation),
        onSome: ([held, move]) =>
            Effect.flatMap(simple.context.hosts.programs(held), (usage) => {
                const inner = new SimpleCommand({ ...simple, words });
                return Effect.map(move(inner, inner.invoke(Program.Builtin({ name: held }), usage)), (flow) => new Flow({ ...flow, found: [new Invocation({ ...invocation, inner: flow.found })] }));
            }),
    });
};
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
    builtin: delegate,
    unset: unsetNames,
    set: setPosition,
    read: end(
        assign((given) => [...given, 'REPLY'], Binding.Unknown({ origins: HashSet.make(Origin.Input()) })),
        keep,
    ),
    shift: end(shift, keep),
    source: include,
    '.': include,
    eval: evaluate,
    echo: spawn(echo),
    printf: printFormatted,
};

// --- [DISPATCH]

const branchBinary = (binary: Extract<Command, { readonly type: 'BinaryCmd' }>, state: State, context: Context): Effect.Effect<Flow, ShellError> =>
    Option.match(Option.fromUndefinedOr(chains[binary.op]), {
        onNone: () => pipe(binary, state, context),
        onSome: (channel) => Effect.flatMap(run(Array.fromNullishOr(binary.x), state, context), (left) => left.branch(Record.singleton(channel, (met: State) => run(Array.fromNullishOr(binary.y), met, context)))),
    });
const branchIf = (clause: Extract<Command, { readonly type: 'IfClause' }>, stmt: Stmt, state: State, context: Context): Effect.Effect<Flow, ShellError> =>
    Array.isArrayEmpty(clause.cond)
        ? run(clause.then, state, context)
        : Effect.flatMap(run(clause.cond, state, context), (tested) =>
              tested.branch({
                  zero: (met) => run(clause.then, met, context),
                  nonzero: (unmet) => Option.match(Option.fromNullOr(clause.else), { onNone: () => Effect.succeed(Flow.status(Option.some(unmet), Option.none())), onSome: (other) => dispatch(other)(stmt, unmet, context) }),
              }),
          );
const loopWhile = (clause: Extract<Command, { readonly type: 'WhileClause' }>, state: State, context: Context): Effect.Effect<Flow, ShellError> =>
    iterate(state, limit(clause, state, context), (head) => Effect.flatMap(run(clause.cond, head, context.loop(clause, true)), (tested) => (clause.until ? tested.route({ zero: ['nonzero'], nonzero: ['zero'] }) : tested).branch({ zero: (met) => Effect.map(run(clause.do, met, context.loop(clause, false)), cycle) })));
const runCall = (expr: CallExpr, stmt: Stmt, state: State, context: Context): Effect.Effect<Flow, ShellError> =>
    Option.match(unalias(expr, stmt, context), {
        onNone: () => concretize([expr, ...stmt.redirs], state, context, (scope) => execute(expr, stmt, state, scope, context)),
        onSome: ({ source, names }) =>
            context.hosts.parse(source, context.script.dialect).pipe(
                Effect.matchEffect({
                    onFailure: () => concretize([expr, ...stmt.redirs], state, context, (scope) => execute(expr, stmt, state, scope, context)),
                    onSuccess: (script) => run(script.tree.syntax.stmts, state, context.read(script, [], names)),
                }),
            ),
    });
const runTry = (clause: Extract<Command, { readonly type: 'TryClause' }>, state: State, context: Context): Effect.Effect<Flow, ShellError> => {
    const tried = run(clause.try?.stmts ?? [], state, context);
    return Array.match(clause.always?.stmts ?? [], {
        onEmpty: () => tried,
        onNonEmpty: (always) =>
            Effect.flatMap(tried, (flow) => {
                const reaching = reached.combineAll([flow.zero, flow.nonzero, flow.breaks, flow.continues, flow.returns, flow.exits]);
                return Option.match(reaching, {
                    onNone: () => Effect.succeed(flow),
                    onSome: (next) => Effect.map(run(always, next, context), (after) => Flow.join([flow.route({ zero: [], nonzero: [] }), after]).prepend(flow.found)),
                });
            }),
    });
};
const forms: { readonly [T in Command['type']]: (form: Extract<Command, { readonly type: T }>) => Form } = {
    CallExpr: (expr) => (stmt, state, context) => runCall(expr, stmt, state, context),
    Block:
        ({ stmts }) =>
        (_, state, context) =>
            run(stmts, state, context),
    Subshell:
        ({ stmts }) =>
        (_, state, context) =>
            Effect.map(run(stmts, state, context.enter(Within.Subshell())), (flow) => flow.contain(state)),
    BinaryCmd: (binary) => (_, state, context) => branchBinary(binary, state, context),
    IfClause: (clause) => (stmt, state, context) => branchIf(clause, stmt, state, context),
    WhileClause: (clause) => (_, state, context) => loopWhile(clause, state, context),
    ForClause: (clause) => (_, state, context) =>
        Option.match(Option.fromNullOr(clause.loop), {
            onNone: () => repeat(clause, state, context, Function.identity),
            onSome: (iteration) =>
                Match.value(iteration).pipe(
                    Match.when({ type: 'WordIter' }, (words) => concretize(words.items, state, context, (scope) => enumerate(clause, words.items, words.name?.value ?? '', state, scope, context))),
                    Match.orElse((loop) => concretize([loop], state, context, () => repeat(clause, state, context, (head) => forget(loop, head)))),
                ),
        }),
    RepeatClause: (clause) => (_, state, context) => concretize(Array.fromNullishOr(clause.count), state, context, () => repeat(clause, state, context, Function.identity)),
    CaseClause: (clause) => (_, state, context) => concretize([...Array.fromNullishOr(clause.word), ...clause.items.flatMap(({ patterns }) => patterns)], state, context, (scope) => select(clause, state, scope, context)),
    FuncDecl: (declared) => (stmt, state, context) => {
        const names = [...Array.fromNullishOr(declared.name), ...declared.names].map(({ value }) => value);
        return Effect.succeed(Flow.status(Option.some(state.define(names, declared.body ?? stmt, context.script)), Option.none()));
    },
    DeclClause: (clause) => (stmt, state, context) => concretize([clause, ...stmt.redirs], state, context, (scope) => Effect.succeed(declare(clause, new SimpleCommand({ stmt, words: [], assigns: [], redirections: redirect(stmt, scope, context), scope, state, context })))),
    ArithmCmd: (clause) => (_, state, context) => concretize([clause], state, context, () => Effect.succeed(Flow.status(Option.some(forget(clause, state)), Option.some(forget(clause, state))))),
    LetClause: (clause) => (_, state, context) => concretize([clause], state, context, () => Effect.succeed(Flow.status(Option.some(forget(clause, state)), Option.some(forget(clause, state))))),
    TestClause: (clause) => (_, state, context) => concretize([clause], state, context, () => Effect.succeed(Flow.status(Option.some(state), Option.some(state)))),
    TimeClause: (clause) => (_, state, context) => run(Array.fromNullishOr(clause.stmt), state, context),
    TestDecl: (clause) => (_, state, context) => run(Array.fromNullishOr(clause.body), state, context),
    CoprocClause: (clause) => (_, state, context) => Effect.map(run(Array.fromNullishOr(clause.stmt), state, context.set({ background: true })), (flow) => Flow.status(Option.some(state), Option.none(), flow.found)),
    TryClause: (clause) => (_, state, context) => runTry(clause, state, context),
};
const dispatch = Match.type<Command>().pipe(Match.discriminatorsExhaustive('type')(forms));
const analyze = Effect.fnUntraced(function* (script: Script, hosts: Hosts): Effect.fn.Return<readonly Invocation[], ShellError> {
    const files = yield* Ref.make(HashMap.empty<string, Option.Option<string>>());
    const at = { within: [], stage: Option.none(), stdin: Stdin.Inherited(), background: false, repeated: Option.none() };
    const context = new Context({ hosts: { ...hosts, origin: script, files }, script, remote: Option.none(), visited: HashSet.make([Option.none(), script.source] as const), aliased: new Set(), calls: new Set(), at });
    return Array.dedupe((yield* run(script.tree.syntax.stmts, State.start(script.scope, script.dialect), context)).found);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { analyze };
