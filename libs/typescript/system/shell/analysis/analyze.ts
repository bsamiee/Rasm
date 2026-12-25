import { Array, Chunk, Effect, Equal, Filter, Function, HashMap, Match, Number, Option, Predicate, Record, String, Struct } from 'effect';
import { type ArithmExpr, type Assign, BinCmdOperator, CaseOperator, type Command, type CStyleLoop, LangVariant, type Node, RedirOperator, type Stmt, type Word, type WordIter } from 'sh-syntax';
import { Arguments } from '#/analysis/arguments';
import { Context } from '#/analysis/context';
import { evaluateTest } from '#/analysis/evaluate-test';
import { Flow } from '#/analysis/flow';
import { Invocation } from '#/analysis/invocation';
import type { ShellError } from '#/errors';
import type { Expansion } from '#/evaluation/expansion';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import { Scope } from '#/evaluation/scope';
import { Dialect } from '#/syntax/dialect';
import type { Script } from '#/syntax/script';
import { Tree } from '#/syntax/tree';

// --- [VALUES] --------------------------------------------------------------------------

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
const arithmetic: ReadonlySet<string | undefined> = new Set(['ArithmCmd', 'ArithmExp', 'BinaryArithm', 'CallArithm', 'CStyleLoop', 'FlagsArithm', 'LetClause', 'ParenArithm', 'UnaryArithm'] satisfies readonly Node['type'][]);
const subscripts: ReadonlySet<string | null> = new Set(['index', 'offset', 'length', 'subscripts']);
const escapes: Record.ReadonlyRecord<string, string> = { '%%': '%', '\\\\': '\\', '\\n': '\n', '\\t': '\t' };
const settling: ReadonlySet<Command['type']> = new Set(['CallExpr', 'DeclClause', 'TestClause', 'ArithmCmd', 'LetClause', 'Subshell']);
const remoteShell = Dialect.posix('sh', {});

// --- [TYPES] ---------------------------------------------------------------------------

type CommandWord = Arguments['subcommands'][number];
type Redirection = Invocation['redirections'][number];
type Transfer = (invocation: Invocation, scope: Scope, context: Context) => Effect.Effect<Flow, ShellError>;
type Site = { readonly stmt: Stmt; readonly scope: Scope; readonly context: Context };

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NAMES]

const identifiersOf = (links: ReturnType<Script['tree']['reach']>): readonly string[] =>
    links.flatMap(({ node, parent, prop }) => {
        const isArithmetic = node.type === 'Word' && (arithmetic.has(parent?.type) || subscripts.has(prop));
        const read = isArithmetic ? node.parts.flatMap((part) => (part.type === 'DblQuoted' ? part.parts : [part])).flatMap((part) => (part.type === 'Lit' || part.type === 'SglQuoted' ? (part.value.match(/[A-Z_a-z]\w*/gv) ?? []) : [])) : [];
        return node.type === 'ParamExp' ? Array.fromNullishOr(node.param?.value) : read;
    });
const localsIn = (body: Stmt, script: Script): readonly string[] =>
    script.tree.reach(body).flatMap(({ node }) => {
        const [head, ...others] = node.type === 'CallExpr' ? node.args.map(({ parts: [part] }) => (part?.type === 'Lit' ? part.value : '')) : [];
        const declared = node.type === 'DeclClause' && ['local', 'declare', 'typeset'].includes(node.variant?.value ?? '') ? node.args.flatMap(({ name }) => Array.fromNullishOr(name?.value)) : [];
        return head === 'local' ? others.flatMap((text) => /^[A-Z_a-z]\w*/v.exec(text) ?? []) : declared;
    });
const pass = (words: readonly CommandWord[]): Scope['positional'] => (words.every(({ exact }) => exact) ? Option.some(words.map(({ parameter }) => parameter)) : Option.none());
const declare = (scope: Scope, { field, text }: CommandWord, exported?: boolean): Scope => {
    const written = Option.getOrElse(text, () => field.prefix);
    const cut = written.indexOf('=');
    const name = cut === -1 ? written : written.slice(0, cut);
    const value = cut === -1 ? scope.get(name) : Parameter.from(Option.map(text, String.slice(cut + 1)), field.origins);
    return Scope.identifier.test(name) && (cut !== -1 || Option.isSome(text)) ? scope.set(name, value, exported) : scope;
};

// --- [WORDS]

const wordsOf = ({ fields, exact }: Expansion, word: Word): readonly CommandWord[] => fields.map((field) => Arguments.word({ field, exact, node: fields.length === 1 ? Option.some(Equal.byReferenceUnsafe(word)) : Option.none() }));
const evaluate = ({ name, value, array, index, append }: Assign, scope: Scope, context: Context) => {
    const elements = array?.elems.map((element) => element.value ?? undefined) ?? [];
    const [after, expansions] = context.expand([...Array.fromNullishOr(value), ...elements.filter(Predicate.isNotUndefined)], scope);
    const { dialect } = scope;
    const current = scope.get(name?.value ?? '');
    const items = Option.all(expansions.flatMap(({ fields, exact }) => fields.map(({ text }) => (exact ? text : Option.none()))));
    const isKeyed = array?.elems.some((element) => element.index !== null) === true;
    const single = expansions[0]?.parameter ?? Parameter.of('');
    const list = Option.match(isKeyed || (array !== null && Option.isNone(current.items) && current.list) ? Option.none() : items, {
        onNone: () =>
            Parameter.unknown(
                expansions.flatMap(({ parameter }) => Array.fromIterable(parameter.origins)),
                true,
            ),
        onSome: Parameter.listed,
    });
    const written = array === null ? single : list;
    const place = index === null ? Option.some(0n) : context.calculate(index, scope)[1];
    const shown = value === null ? [array === null ? Arguments.word('') : Arguments.word({ field: Field.unknown(...list.origins), exact: false, node: Option.none() })] : expansions.flatMap((expansion) => wordsOf(expansion, value)).slice(0, 1);
    const appended = append ? current.append(written) : written;
    const isPlaced = index !== null || (array === null && current.list && !dialect.isZsh);
    return { scope: after, name: name?.value ?? '', parameter: isPlaced ? current.put(place, single, append, dialect) : appended, shown, failed: expansions.some(({ failed }) => Option.isSome(failed)) };
};
const thresholdsOf = (clause: Node, scope: Scope, context: Context): ReadonlySet<string> => {
    const held = HashMap.toValues(scope.variables.listed).flatMap(({ values }) => values.flatMap(({ items }) => Option.getOrElse(items, () => [])));
    const written = context.script.tree.reach(clause).flatMap(({ node }) => (node.type === 'Word' ? Option.toArray(context.script.expand(node).text) : []));
    return new Set([...held, ...written]);
};

// --- [REDIRECTIONS]

const opens = ({ descriptor, modes: held }: Redirection, number: string, ...some: Redirection['modes']): boolean => Option.getOrElse(descriptor, () => number) === number && some.some((mode) => held.includes(mode));
const redirect = ({ redirs }: Stmt, scope: Scope, context: Context): readonly Redirection[] =>
    redirs.map(({ op, n, word, hdoc }) => {
        const [, [expansion]] = context.expand(Array.fromNullishOr(hdoc ?? word), scope);
        const written = expansion === undefined ? Option.none() : Option.orElseSome(Array.head(expansion.fields), () => Field.unknown(Origin.Unsupported()));
        const held = modes[op] ?? [];
        return { modes: held, descriptor: Option.fromNullishOr(n?.value), target: held.includes('duplicate') ? written : Option.map(written, (field) => field.resolve(context.cwd(scope))), text: expansion === undefined ? Option.none() : Option.map(expansion.text, (body) => (hdoc === null ? `${body}\n` : body)) };
    });
const supply = (redirections: readonly Redirection[], inherited: Invocation['stdin']): Invocation['stdin'] =>
    Option.match(
        Array.findLast(redirections, (redirection) => opens(redirection, '0', 'read', 'feed', 'duplicate')),
        {
            onNone: () => inherited,
            onSome: ({ modes: held, target, text }) => {
                const copied = held.includes('duplicate');
                const closed = Option.contains(Option.flatMap(target, Struct.get('text')), copied ? '-' : '/dev/null');
                const file = Invocation.Stdin.File({ path: Option.getOrElse(copied ? Option.none() : target, () => Field.unknown(Origin.Unsupported())) });
                const opened = closed ? Invocation.Stdin.Closed() : file;
                return held.includes('feed') ? Invocation.Stdin.Text({ text }) : opened;
            },
        },
    );
const record = (invocation: Invocation, context: Context, printed: Option.Option<string> = Option.none()): Effect.Effect<void> => {
    const { redirections, stdin, arguments: args } = invocation;
    const copies = args.flags.length === 0 && Option.exists(args.input, ({ roles }) => roles.includes('copy'));
    const copied = copies && stdin._tag === 'Text' ? stdin.text : Option.none<string>();
    const redirected = redirections.flatMap((redirection) => (redirection.modes.includes('write') ? Option.toArray(redirection.target).map((target) => ({ target, written: opens(redirection, '1', 'print') ? Option.orElse(printed, () => copied) : Option.none(), append: redirection.modes.includes('append') })) : []));
    const files = [...args.effects.writes.map((target) => ({ target, written: copied, append: false })), ...redirected];
    return Option.isNone(context.remote) ? Effect.forEach(files, ({ target, written, append }) => Option.match(target.text, { onNone: () => Effect.void, onSome: (file) => context.store(file, written, append) }), { discard: true }) : Effect.void;
};

// --- [CONTROL]

const concretize = Effect.fnUntraced(function* (nodes: readonly Node[], scope: Scope, context: Context, each: (scope: Scope, context: Context) => Effect.Effect<Flow, ShellError>, read: readonly string[] = []): Effect.fn.Return<Flow, ShellError> {
    const links = nodes.flatMap((node) => context.script.tree.reach(node));
    const bodies = links.flatMap(({ node }) => (node.type === 'CmdSubst' || node.type === 'ProcSubst' ? [node] : []));
    const printers = yield* Effect.forEach(
        bodies,
        Effect.fnUntraced(function* (body) {
            const [, found] = yield* context
                .enter(Invocation.EvaluationContext.Substitution())
                .set({ stage: Option.none() })
                .with({ guarded: scope.dialect.variant === LangVariant.LangBash, breakable: false })
                .capture((inside) => run(body.stmts, scope, inside));
            yield* context.emit(...found);
            return [body, Array.dedupe(found.flatMap(({ leaves }) => leaves).flatMap((leaf) => (leaf.inner.length === 0 ? [leaf.label] : [])))] as const;
        }),
    );
    const inside = bodies.length === 0 ? context : context.with({ programs: new Map([...context.programs, ...printers]) });
    return Flow.join(yield* Effect.forEach(yield* context.alternatives(scope, ['HOME', 'IFS', ...read, ...identifiersOf(links)]), (held) => each(held, inside)));
});
const iterate = (entry: Scope, finite: ReadonlySet<string>, context: Context, round: (head: Scope) => Effect.Effect<Flow, ShellError>, isWidening = false): Effect.Effect<Flow, ShellError> =>
    round(entry).pipe(
        Effect.zip(context.isSpent),
        Effect.flatMap(([flow, isSpent]) => {
            const left = flow.route({ zero: ['zero', 'breaks'], nonzero: ['nonzero', 'breaks'], breaks: [], continues: [] });
            const unrolls = !isWidening && !isSpent && Option.isNone(flow.zero) && Option.isNone(flow.nonzero);
            const next = Option.match(flow.continues, { onNone: () => entry, onSome: (again) => (unrolls ? again : entry.widen(entry.join(again), finite)) });
            const again = () => Effect.map(iterate(next, finite, context, round, !unrolls), (rest) => (unrolls ? Flow.join([left, rest]) : rest));
            return Equal.equals(next, entry) ? Effect.succeed(left) : again();
        }),
    );
const repeat = (clause: Extract<Command, { readonly do: readonly Stmt[] }>, scope: Scope, context: Context, enter: (head: Scope) => Scope = Function.identity): Effect.Effect<Flow, ShellError> =>
    iterate(enter(scope), thresholdsOf(clause, scope, context), context, (head) => Effect.map(run(clause.do, enter(head), context.loop(clause, false)), (flow) => Flow.join([Flow.of('zero', head), flow.cycle()])));
const run = (stmts: readonly Stmt[], scope: Scope, context: Context): Effect.Effect<Flow, ShellError> =>
    Effect.reduce(
        stmts,
        () => Flow.of('zero', scope),
        (flow, stmt) => flow.andThen((next) => perform(stmt, next, context)),
    );
const perform = (stmt: Stmt, scope: Scope, context: Context): Effect.Effect<Flow, ShellError> => {
    const { cmd, redirs, negated } = stmt;
    const background = Tree.isAsynchronous(stmt);
    const guarded = context.guarded || negated;
    const detached = (background ? context.set({ background: true, stdin: Invocation.Stdin.Closed() }) : context).with({ guarded });
    const execute = (from: Scope, inside: Context): Effect.Effect<Flow, ShellError> => (cmd === null ? Effect.succeed(Flow.status(Option.some(from))) : dispatch(cmd, { stmt, scope: from, context: inside }));
    const redirected = Effect.fnUntraced(function* (from: Scope, inside: Context): Effect.fn.Return<Flow, ShellError> {
        const redirections = redirect(stmt, from, inside);
        const flow = yield* execute(from, inside.set({ stdin: supply(redirections, inside.at.stdin) }));
        const files = inside.invoke({ stmt, words: [], assigns: [], redirections }, from, Invocation.Program.Shell());
        yield* Effect.andThen(inside.emit(files), record(files, inside));
        return flow;
    });
    const flow = redirs.length === 0 || cmd?.type === 'CallExpr' || cmd?.type === 'DeclClause' ? execute(scope, detached) : concretize(redirs, scope, detached, redirected, ['PWD']);
    return Effect.map(flow, (done) => {
        const ran = background ? Flow.status(Option.some(scope)) : done;
        const isEnding = !guarded && cmd !== null && (settling.has(cmd.type) || isPipeline(cmd)) && Option.exists(ran.nonzero, (held) => held.holds('errexit'));
        const left = isEnding ? ran.route({ nonzero: [], exits: ['exits', 'nonzero'] }) : ran;
        return negated ? left.negate() : left;
    });
};
const isPipeline = (cmd: Command): cmd is Extract<Command, { readonly type: 'BinaryCmd' }> => cmd.type === 'BinaryCmd' && (cmd.op === BinCmdOperator.Pipe || cmd.op === BinCmdOperator.PipeAll);
const stages = (stmt: Stmt): readonly Stmt[] => (stmt.cmd !== null && isPipeline(stmt.cmd) && !stmt.negated ? [stmt.cmd.x, stmt.cmd.y].flatMap(Array.fromNullishOr).flatMap(stages) : [stmt]);

// --- [NESTING]

const nest = Effect.fnUntraced(function* (invocation: Invocation, scope: Scope, context: Context): Effect.fn.Return<Invocation, ShellError> {
    const { arguments: args, stdin } = invocation;
    const name = Option.getOrElse(invocation.name, () => '');
    const directory = Option.map(Array.last(args.collect('directory').flatMap(({ words }) => words)), ({ field }) => Parameter.from(field.resolve(context.cwd(scope)).text));
    const entered = Option.match(directory, { onNone: () => scope, onSome: (path) => scope.set('PWD', path) });
    const assigned = invocation.assigns.reduce((held, { name: key, value }) => held.set(key, value.parameter, true), entered);
    const unset = args
        .collect('unset')
        .flatMap(({ words }) => words.flatMap(({ text }) => Option.toArray(text)))
        .reduce((held, key) => held.set(key, Parameter.unset), assigned);
    const environment = args
        .collect('assignment')
        .flatMap(({ words }) => words)
        .reduce((held, word) => declare(held, word, true), unset);
    const inside = context.enter(Invocation.EvaluationContext.Wrapper({ name })).set({ stage: Option.none(), background: false });
    const isFed = Option.exists(args.input, ({ roles }) => roles.includes('command'));
    const wrapped = inside.set({ stdin: isFed ? Invocation.Stdin.Closed() : stdin });
    const commands = yield* Effect.forEach(args.commands, (words) => {
        const [head] = words;
        const command = { stmt: invocation.stmt, words, assigns: [], redirections: invocation.redirections };
        return Option.fromUndefinedOr(head).pipe(
            Option.flatMapNullishOr(({ text }) => Option.getOrUndefined(text)),
            Option.match({
                onNone: () => Effect.succeed(wrapped.invoke(command, entered, Invocation.Program.Unknown({ origin: Origin.Command({ name: Option.none() }) }))),
                onSome: (written) => {
                    const short = written.slice(written.lastIndexOf('/') + 1);
                    return Effect.flatMap(context.services.programs(short), (usage) => nest(wrapped.invoke(command, entered, Invocation.Program.External({ name: short }), usage), environment, wrapped));
                },
            }),
        );
    });
    const remote = args.host.pipe(
        Option.map(({ field }) => field),
        Option.orElse(() => context.remote),
    );
    const isRemote = Option.isSome(remote);
    const shell = Option.fromUndefinedOr(invocation.words[0]).pipe(
        Option.flatMap(Struct.get('text')),
        Option.getOrElse(() => name),
    );
    const fed = stdin._tag === 'Text' ? { source: Effect.succeed(stdin.text), stdin: Invocation.Stdin.Text({ text: Option.none() }) } : { source: Effect.succeedNone, stdin };
    const bodies = [
        ...args.scripts.map((script) => ({ ...script, source: Effect.succeed(script.text), frames: [], stdin })),
        ...args.files.flatMap((file) => (file.shell ? [{ ...file, source: context.fetch(file.path, remote), frames: Option.toArray(file.path.text).map((path) => Invocation.EvaluationContext.File({ path })), stdin }] : [])),
        ...Option.toArray(args.input).flatMap(({ roles }) => (roles.includes('script') || roles.includes('shell') ? [{ ...fed, shell: roles.includes('shell'), zero: Option.none<CommandWord>(), operands: args.operands.map(({ word }) => word), frames: [] }] : [])),
    ];
    const inner = yield* Effect.forEach(
        bodies,
        Effect.fnUntraced(function* (body) {
            const dialect = isRemote ? Option.some(remoteShell) : yield* context.services.probe(body.shell ? shell : 'sh', context.script.dialect.environment);
            const opened = yield* inside.open(yield* body.source, dialect, remote);
            return yield* Option.match(opened, {
                onNone: () => Effect.succeedNone,
                onSome: (within) => {
                    const { scope: started, tree, dialect: held } = within.script;
                    const zero = body.zero.pipe(
                        Option.flatMap(Struct.get('text')),
                        Option.getOrElse(() => held.binary),
                    );
                    const from = isRemote ? new Scope({ ...environment.havoc(), dialects: started.dialects, positional: Option.some([]), name: 'sh' }) : environment.enter(body.shell ? started.configure(switches(invocation.words.slice(1)).flat()) : started, pass(body.operands), zero);
                    const captured = within
                        .with({ aliased: new Set(), guarded: false, breakable: false, called: false })
                        .enter(...body.frames)
                        .set({ stdin: body.stdin })
                        .capture((deeper) => run(tree.syntax.stmts, from, deeper));
                    return captured.pipe(
                        Effect.map(([, found]) => found),
                        Effect.asSome,
                    );
                },
            });
        }),
    );
    return new Invocation({ ...invocation, inner: [...commands, ...Array.getSomes(inner).flat()], opaque: invocation.opaque || inner.some(Option.isNone) });
});

// --- [BUILTINS]

const store = (scope: Scope, { program, arguments: args }: Invocation, written: Parameter, implied: readonly string[] = []): Scope => {
    const names = Option.all(args.collect('variable').flatMap(({ words }) => words.map(Struct.get('text'))));
    return program._tag === 'Builtin' ? Option.match(names, { onNone: () => scope.havoc(), onSome: (given) => [...implied, ...given].reduce((held, name) => held.set(name, written), scope) }) : scope;
};
const spawn =
    (print: (words: readonly string[]) => Option.Option<string> = Option.none, finish: (scope: Scope, invocation: Invocation, printed: Option.Option<string>) => Flow = (scope, invocation, printed) => Flow.either(store(scope, invocation, Parameter.from(printed)))): Transfer =>
    (invocation, scope, context) => {
        const printed = Option.flatMap(invocation.args, print);
        return nest(invocation, scope, context).pipe(
            Effect.tap((nested) => Effect.andThen(record(invocation, context, printed), context.emit(nested))),
            Effect.map(() => finish(scope, invocation, printed)),
        );
    };
const move =
    (change: (scope: Scope, invocation: Invocation) => Flow): Transfer =>
    (invocation, scope, context) =>
        Effect.as(context.emit(invocation), change(scope, invocation));
const leave =
    (channel: 'breaks' | 'continues'): Transfer =>
    (invocation, scope, context) =>
        Effect.as(context.emit(invocation), context.breakable || scope.dialect.isZsh ? Flow.of(channel, context.breakable ? scope : scope.exited(Parameter.unknown())) : Flow.status(Option.some(scope)));
const finish =
    (channel: 'returns' | 'exits'): Transfer =>
    (invocation, scope, context) => {
        const isStray = channel === 'returns' && !context.called && scope.dialect.variant === LangVariant.LangBash && !scope.dialect.options.posix;
        const ended = Flow.of(channel, invocation.words.length === 1 ? scope : scope.exited(invocation.args.pipe(Option.flatMap(Array.head), Parameter.from)));
        return Effect.as(context.emit(invocation), isStray ? Flow.status(Option.none(), Option.some(scope)) : ended);
    };
const succeeds = (change: (scope: Scope, invocation: Invocation) => Scope = Function.identity) => move((scope, invocation) => Flow.status(Option.some(change(scope, invocation))));
const mayFail = (change: (scope: Scope, invocation: Invocation) => Scope) => move((scope, invocation) => Flow.status(Option.some(change(scope, invocation)), Option.some(scope)));
const receives = (...implied: readonly string[]) => spawn(Option.none, (scope, invocation) => Flow.either(store(scope, invocation, Parameter.unknown([Origin.Input()]), implied)));
const switches = (words: readonly CommandWord[]): readonly (readonly (readonly [name: string, on: boolean])[])[] => {
    const texts = words.map(({ text }) => Option.getOrElse(text, () => ''));
    const named = (at: number) => /^(?<sign>[+\-])[A-Za-z]*o$/v.exec(texts[at - 1] ?? '')?.groups?.['sign'];
    return Array.takeWhile(texts, (text, at) => /^[+\-][A-Za-z]/v.test(text) || named(at) !== undefined).map((text, at) => (named(at) === undefined ? Array.fromIterable(text.slice(1)).map((letter) => [letter, text.startsWith('-')] as const) : [[text, named(at) === '-'] as const]));
};
const configures = (state: (flags: string) => Option.Option<boolean>) =>
    succeeds((scope, invocation) => {
        const [flags, names] = Array.partition(
            Option.getOrElse(invocation.args, () => []),
            Filter.fromPredicate(String.startsWith('-')),
        );
        return Option.match(state(flags.join('')), { onNone: () => scope, onSome: (on) => scope.configure(names.map((name) => [name, on])) });
    });
const declares = (exported?: boolean) => succeeds((scope, { words }) => words.slice(1).reduce((held, word) => declare(held, word, exported), scope));
const tests: Transfer = (invocation, scope, context) => {
    const verdict = Option.flatMap(invocation.args, (given) => evaluateTest(given.at(-1) === ']' && invocation.runs('[') ? given.slice(0, -1) : given, scope, context));
    return Effect.as(context.emit(invocation), Flow.decide(verdict, scope));
};
const chdir: Transfer = Effect.fnUntraced(function* (invocation, scope, context) {
    const named = Option.filter(invocation.args, (given) => given.length <= 1 && !given.some(String.startsWith('-')));
    const target = Option.flatMap(named, ([directory]) => Option.orElse(Option.fromUndefinedOr(directory), () => scope.get('HOME').text));
    const moved = Option.flatMap(target, (directory) => Option.flatMap(directory.startsWith('/') ? Option.some('/') : scope.get('PWD').text, (base) => Field.known(directory).resolve(Field.known(base)).text));
    const present = Option.isSome(context.remote) ? Option.none() : moved;
    const isEntered = yield* Option.match(present, { onNone: () => Effect.succeed(false), onSome: context.services.directory });
    yield* context.emit(invocation);
    return Flow.status(Option.some(scope.set('OLDPWD', scope.get('PWD')).set('PWD', Parameter.from(moved))), isEntered ? Option.none() : Option.some(scope));
});
const stray = mayFail((scope) => scope.set('PWD', Parameter.unknown()));
const include: Transfer = Effect.fnUntraced(function* (invocation, scope, context) {
    const file = Array.head(invocation.arguments.files);
    const source = yield* Option.match(file, { onNone: () => Effect.succeedNone, onSome: ({ path }) => context.fetch(path) });
    const opened = yield* context.open(source, Option.some(context.script.dialect));
    yield* context.emit(new Invocation({ ...invocation, opaque: invocation.opaque || Option.isNone(opened) }));
    return yield* Option.match(Option.all([file, opened]), {
        onNone: () => Effect.succeed(Flow.either(scope.havoc())),
        onSome: ([{ path, operands }, within]) => {
            const isGiven = operands.length > 0;
            const frames = Option.toArray(path.text).map((held) => Invocation.EvaluationContext.File({ path: held }));
            return Effect.map(run(within.script.tree.syntax.stmts, isGiven ? scope.position(pass(operands)) : scope, within.with({ called: true }).enter(...frames)), (flow) => flow.conclude((after) => (isGiven ? after.position(scope.positional) : after)));
        },
    });
});
const interpret: Transfer = Effect.fnUntraced(function* (invocation, scope, context) {
    const source = Option.map(invocation.args, (given) => (given[0] === '--' ? given.slice(1) : given).join(' '));
    const opened = yield* context.open(source, Option.some(context.script.dialect));
    yield* context.emit(invocation);
    return yield* Option.match(opened, {
        onNone: () => Effect.as(context.emit(context.invoke({ ...invocation, words: [], assigns: [] }, scope, Invocation.Program.Unknown({ origin: Origin.Script() }))), Flow.either(scope.havoc())),
        onSome: (within) => run(within.script.tree.syntax.stmts, scope, within.enter(Invocation.EvaluationContext.Eval())),
    });
});
const select: Transfer = Effect.fnUntraced(function* (invocation, scope, context) {
    const [words = []] = invocation.arguments.commands;
    const name = Array.head(words).pipe(
        Option.flatMap(Struct.get('text')),
        Option.filter((held) => context.script.dialect.builtins.has(held)),
    );
    const transfer = Option.flatMap(name, (held) => Record.get(transfers, held));
    return yield* Option.match(Option.all([name, transfer]), {
        onNone: () => spawn()(invocation, scope, context),
        onSome: Effect.fnUntraced(function* ([held, apply]) {
            const inner = context.invoke({ ...invocation, words }, scope, Invocation.Program.Builtin({ name: held }), yield* context.services.programs(held));
            const [flow, found] = yield* context.capture((inside) => apply(inner, scope, inside));
            yield* context.emit(new Invocation({ ...invocation, inner: found }));
            return flow;
        }),
    });
});
const transfers: Record.ReadonlyRecord<string, Transfer> = {
    ':': succeeds(),
    true: succeeds(),
    false: move((scope) => Flow.status(Option.none(), Option.some(scope))),
    test: tests,
    '[': tests,
    break: leave('breaks'),
    continue: leave('continues'),
    return: finish('returns'),
    exit: finish('exits'),
    exec: (invocation, scope, context) => spawn(Option.none, (held) => (invocation.arguments.commands.length > 0 ? Flow.of('exits', held) : Flow.either(held)))(invocation, scope, context),
    cd: chdir,
    chdir,
    pushd: (invocation, scope, context) => (Option.exists(invocation.args, Predicate.isTupleOf(1)) ? chdir : stray)(invocation, scope, context),
    popd: stray,
    builtin: select,
    command: select,
    export: declares(true),
    readonly: declares(),
    local: declares(),
    declare: declares(),
    typeset: declares(),
    unset: succeeds((scope, invocation) => {
        const names = Option.match(invocation.args, { onNone: () => scope.havoc(), onSome: Array.reduce(scope, (held, name) => (Scope.identifier.test(name) ? held.set(name, Parameter.unset) : held.set(name.replace(/\[.*/v, ''), Parameter.unknown([], true)))) });
        return invocation.has('-f') && !invocation.has('-v') ? scope : names;
    }),
    set: succeeds((scope, { words: [, ...given] }) => {
        const options = switches(given);
        const [mark, ...rest] = given.slice(options.length);
        const operands = mark === undefined || !mark.spells('--') ? given.slice(options.length) : rest;
        const after = scope.configure(options.flat());
        return mark === undefined ? after : after.position(mark.spells('-') ? Option.none() : pass(operands));
    }),
    shopt: configures((flags) => (/[su]/v.test(flags) ? Option.some(flags.includes('s')) : Option.none())),
    setopt: configures(() => Option.some(true)),
    unsetopt: configures(() => Option.some(false)),
    read: receives('REPLY'),
    mapfile: receives('MAPFILE'),
    readarray: receives('MAPFILE'),
    getopts: receives('OPTARG', 'OPTIND'),
    shift: move((scope, invocation) => {
        const places = Option.flatMap(invocation.args, ([written = '1']) => Option.liftPredicate(Number.Number(written), (count) => /^\d+$/v.test(written) && Number.Number.isSafeInteger(count)));
        const isShifted = Option.zipWith(scope.positional, places, (held, dropped) => dropped <= held.length);
        const after = scope.position(Option.zipWith(scope.positional, places, (held, dropped) => held.slice(dropped)));
        return Flow.status(Option.contains(isShifted, false) ? Option.none() : Option.some(after), Option.contains(isShifted, true) ? Option.none() : Option.some(scope));
    }),
    source: include,
    '.': include,
    eval: interpret,
    echo: spawn((words) => {
        const isBare = words[0] === '-n';
        const shown = isBare ? words.slice(1) : words;
        return shown.some(String.includes('\\')) || shown[0]?.startsWith('-') === true ? Option.none() : Option.some(`${shown.join(' ')}${isBare ? '' : '\n'}`);
    }),
    printf: spawn((words) => {
        const [format = '', ...given] = words[0] === '-v' ? words.slice(2) : words;
        const tokens = format.split(/(?<token>%%|%s|\\[\\nt])/v);
        const slots = tokens.filter((token) => token === '%s').length;
        const rounds = slots === 0 ? 1 : Math.max(1, Math.ceil(given.length / slots));
        const [, lines] = Array.mapAccum(Array.makeBy(rounds, () => tokens).flat(), 0, (at, token) => (token === '%s' ? [at + 1, given[at] ?? ''] : [at, escapes[token] ?? token]));
        return !format.startsWith('-') && tokens.every((token, at) => at % 2 === 1 || !/[%\\]/v.test(token)) ? Option.some(lines.join('')) : Option.none();
    }),
};

// --- [COMMANDS]

const call = Effect.fnUntraced(function* (name: string, command: Parameters<Context['invoke']>[0], scope: Scope, context: Context): Effect.fn.Return<Flow, ShellError> {
    const own = context.script.dialect.builtins.has(name);
    const short = name.slice(name.lastIndexOf('/') + 1);
    const usage = yield* context.services.programs(own ? name : short);
    const transfer = Option.getOrElse(own ? Record.get(transfers, name) : Option.none(), () => spawn());
    const program = own ? Invocation.Program.Builtin({ name }) : Invocation.Program.External({ name: short });
    const flows = yield* Effect.forEach(
        scope.functions.get(name),
        Option.match({
            onNone: () => transfer(context.invoke(command, scope, program, usage), scope, context),
            onSome: ({ body, script }) => {
                const isRecursive = context.calls.has(body);
                const inside = context.with({ script, calls: new Set([...context.calls, body]), breakable: false, called: true }).enter(Invocation.EvaluationContext.Function({ name }));
                const called = Effect.map(perform(body, scope.position(pass(command.words.slice(1))), inside), (flow) => flow.conclude((after) => after.restore(scope, localsIn(body, script))));
                return Effect.andThen(context.emit(context.invoke(command, scope, isRecursive ? Invocation.Program.Unknown({ origin: Origin.Recursion() }) : Invocation.Program.Function({ name }))), isRecursive ? Effect.succeed(Flow.either(scope.havoc())) : called);
            },
        }),
    );
    return Flow.join(flows);
});
const execute = (expr: Extract<Command, { readonly type: 'CallExpr' }>, { stmt, scope, context }: Site): Effect.Effect<Flow, ShellError> =>
    concretize(
        [expr, ...stmt.redirs],
        scope,
        context,
        (from, inside) => {
            const { dialect } = from;
            const [read, expansions] = inside.expand(expr.args, from);
            const isBare = expr.args.length === 0;
            const [after, assigns] = Array.mapAccum(expr.assigns, read, (held, assign) => {
                const made = evaluate(assign, held, inside);
                return [isBare ? made.scope.set(made.name, made.parameter, dialect.options.allexport || made.scope.variables.get(made.name).exported) : made.scope, made];
            });
            const words = Array.zipWith(expr.args, expansions, (word, expansion) => wordsOf(expansion, word)).flat();
            const redirections = redirect(stmt, from, inside);
            const command = { stmt, words, assigns: assigns.flatMap(({ name, shown }) => shown.map((value) => ({ name, value }))), redirections };
            const within = inside.set({ stdin: supply(redirections, inside.at.stdin) });
            const isFailed = expansions.some(({ failed }) => Option.isSome(failed)) || assigns.some(Struct.get('failed'));
            const unnamed = () => {
                const invocation = within.invoke(command, after, Invocation.Program.Unknown({ origin: Origin.Command({ name: Option.none() }) }));
                return Effect.as(Effect.andThen(within.emit(invocation), record(invocation, within)), Flow.either(after.havoc()));
            };
            const assigned = () => {
                const files = within.invoke({ ...command, assigns: [] }, after, Invocation.Program.Shell());
                const isSubstituted = expr.assigns.some((assign) => inside.script.tree.reach(assign).some(({ node }) => node.type === 'CmdSubst'));
                return Effect.as(redirections.length === 0 ? Effect.void : Effect.andThen(within.emit(files), record(files, within)), isSubstituted ? Flow.either(after) : Flow.status(Option.some(after)));
            };
            const named = () => Array.head(words).pipe(Option.flatMap(Struct.get('text')), Option.match({ onNone: unnamed, onSome: (name) => call(name, command, after, within) }));
            const performed = words.length === 0 ? assigned : named;
            return isFailed ? Effect.succeed(Flow.of('exits', after)) : performed();
        },
        ['PWD', 'OLDPWD'],
    );
const unalias = (expr: Extract<Command, { readonly type: 'CallExpr' }>, { stmt, scope, context }: Site): Option.Option<Effect.Effect<Flow, ShellError>> => {
    const { dialect, tree, source } = context.script;
    const found = expr.args.flatMap(({ parts: [part, ...others], start, end }, at) => {
        const isPlain = part?.type === 'Lit' && others.length === 0 && !part.value.includes('\\') && !context.aliased.has(part.value);
        return isPlain ? Option.toArray(dialect.alias(part.value, at === 0 && expr.assigns.length === 0)).map((written) => ({ name: part.value, written, start: tree.sourceIndex(start), end: tree.sourceIndex(end) })) : [];
    });
    const [rest, pieces] = Array.mapAccum(
        found,
        stmt.redirs.reduce((from, redirection) => Math.min(from, tree.start(redirection)), tree.start(expr)),
        (from, item) => [item.end, `${source.slice(from, item.start)}${item.written}`],
    );
    const aliased = new Set([...context.aliased, ...found.map(({ name }) => name)]);
    return found.length === 0
        ? Option.none()
        : Effect.option(context.services.parse(`${pieces.join('')}${source.slice(rest, tree.bodyEnd(stmt))}`, dialect)).pipe(Effect.flatMap(Option.match({ onNone: () => execute(expr, { stmt, scope, context }), onSome: (script) => run(script.tree.syntax.stmts, scope, context.with({ script, aliased })) })), Option.some);
};
const compute = (clause: Command, expressions: readonly (ArithmExpr | null)[], { scope, context }: Site): Effect.Effect<Flow, ShellError> =>
    concretize([clause], scope, context, (from, inside) => {
        const start: readonly [Scope, Option.Option<boolean>] = [from, Option.none()];
        const [after, verdict] = expressions.reduce(([held], expression) => {
            const [next, , met] = inside.calculate(expression, held);
            return [next, met];
        }, start);
        return Effect.succeed(Flow.decide(verdict, after));
    });
const dispatch: (command: Command, site: Site) => Effect.Effect<Flow, ShellError> = Match.fn((command: Command, _site: Site) => command).pipe(
    Match.withReturnType<Effect.Effect<Flow, ShellError>>(),
    Match.discriminatorsExhaustive('type')({
        CallExpr: (expr, _, site) => Option.getOrElse(unalias(expr, site), () => execute(expr, site)),
        Block: ({ stmts }, _, { scope, context }) => run(stmts, scope, context),
        Subshell: ({ stmts }, _, { scope, context }) => Effect.map(run(stmts, scope, context.with({ breakable: false }).enter(Invocation.EvaluationContext.Subshell())), (flow) => flow.contain(scope)),
        BinaryCmd: Effect.fnUntraced(function* (binary, _, { scope, context }) {
            const joined = { [BinCmdOperator.AndStmt]: 'zero', [BinCmdOperator.OrStmt]: 'nonzero' } as const;
            const left = Array.fromNullishOr(binary.x);
            const right = Array.fromNullishOr(binary.y);
            const tested = context.with({ guarded: true });
            const chained = Effect.fnUntraced(function* (channel: 'zero' | 'nonzero') {
                return yield* (yield* run(left, scope, tested)).branch(Record.singleton(channel, (met: Scope) => run(right, met, context)));
            });
            const piped = Effect.fnUntraced(function* () {
                const all = [...left, ...right].flatMap(stages);
                const pipeline = context.script.tree.sourceIndex(binary.start);
                const flows = yield* Effect.forEach(all, (stage, index) =>
                    perform(
                        stage,
                        scope,
                        context.with({ breakable: false, guarded: context.guarded || (stage.cmd !== null && settling.has(stage.cmd.type)) }).set({ stage: Option.some({ pipeline, index, count: all.length }), stdin: index === 0 ? context.at.stdin : Invocation.Stdin.Piped({ pipeline, index: index - 1 }) }),
                    ),
                );
                const last = flows.at(-1) ?? Flow.either(scope);
                const ended = scope.dialect.options.lastpipe ? last : last.contain(scope);
                const others = flows.slice(0, -1).map((flow) => flow.contain(scope));
                const isPassing = !scope.holds('pipefail') || others.every(({ zero }) => Option.isSome(zero));
                const isFailing = scope.dialects.some(({ options }) => options.pipefail) && others.some(({ nonzero }) => Option.isSome(nonzero));
                return Flow.join([isPassing ? ended : ended.route({ zero: [], nonzero: ['zero', 'nonzero'] }), ...(isFailing ? [Flow.status(Option.none(), Option.some(scope))] : [])]);
            });
            return yield* binary.op === BinCmdOperator.AndStmt || binary.op === BinCmdOperator.OrStmt ? chained(joined[binary.op]) : piped();
        }),
        IfClause: Effect.fnUntraced(function* (clause, _, { stmt, scope, context }) {
            const tested = clause.cond.length === 0 ? Flow.of('zero', scope) : yield* run(clause.cond, scope, context.with({ guarded: true }));
            const otherwise = (unmet: Scope) => (clause.else === null ? Effect.succeed(Flow.status(Option.some(unmet))) : dispatch(clause.else, { stmt, scope: unmet, context }));
            return yield* tested.branch({ zero: (met) => run(clause.then, met, context), nonzero: otherwise });
        }),
        WhileClause: (clause, _, { scope, context }) =>
            iterate(
                scope,
                thresholdsOf(clause, scope, context),
                context,
                Effect.fnUntraced(function* (head) {
                    const tested = yield* run(clause.cond, head, context.loop(clause, true).with({ guarded: true }));
                    const flow = yield* (clause.until ? tested.negate() : tested).branch({ zero: (met) => Effect.map(run(clause.do, met, context.loop(clause, false)), (ran) => ran.cycle()) });
                    return flow.leave();
                }),
            ),
        ForClause: (clause, _, { scope, context }) => {
            const { loop } = clause;
            const over = (words: WordIter) =>
                concretize(words.items, scope, context, (from, inside) => {
                    const names = Array.dedupe([...Array.fromNullishOr(words.name), ...words.names].map(({ value }) => value));
                    const bind = (to: Scope, value: (at: number) => Parameter) => names.reduce((held, name, at) => held.set(name, value(at)), to);
                    const [, expansions] = inside.expand(words.items, from);
                    const given = Option.all(expansions.flatMap(({ fields, exact }) => (exact ? fields.map(Struct.get('text')) : [Option.none<string>()])));
                    const origins = expansions.flatMap(({ parameter }) => Array.fromIterable(parameter.origins));
                    const step = (group: readonly string[]) => (next: Scope) =>
                        Effect.map(
                            run(
                                clause.do,
                                bind(next, (at) => Parameter.of(group[at] ?? '')),
                                inside.loop(clause, false),
                            ),
                            (flow) => flow.route({ zero: ['zero', 'continues'], continues: [] }),
                        );
                    const anyItem = (next: Scope) => repeat(clause, next, inside, (head) => bind(head, () => Parameter.unknown(origins)));
                    const walk = ([group, ...rest]: readonly (readonly string[])[], flow: Flow): Effect.Effect<Flow, ShellError> =>
                        group === undefined ? Effect.succeed(flow) : Effect.flatMap(inside.isSpent, (isSpent) => (isSpent ? flow.andThen(anyItem) : Effect.flatMap(flow.andThen(step(group)), (next) => walk(rest, next))));
                    const each = (items: readonly string[]) => Effect.map(walk(Array.chunksOf(items, Math.max(names.length, 1)), Flow.of('zero', from)), (flow) => flow.route({ zero: ['zero', 'breaks'], nonzero: ['nonzero', 'breaks'], breaks: [] }));
                    return Option.match(words.items.length === 0 || clause.select ? Option.none() : given, { onNone: () => anyItem(from), onSome: each });
                });
            const count = (steps: CStyleLoop) =>
                concretize([steps], scope, context, (from, inside) =>
                    iterate(
                        inside.calculate(steps.init, from)[0],
                        thresholdsOf(clause, from, inside),
                        inside,
                        Effect.fnUntraced(function* (head) {
                            const [after, , verdict] = steps.cond === null ? [head, Option.none(), Option.some(true)] : inside.calculate(steps.cond, head);
                            const flow = yield* Flow.decide(verdict, after).branch({ zero: (met) => Effect.map(run(clause.do, met, inside.loop(clause, false)), (ran) => ran.cycle()) });
                            return new Flow({ ...flow.leave(), continues: Option.map(flow.continues, (again) => inside.calculate(steps.post, again)[0]) });
                        }),
                    ),
                );
            return loop?.type === 'WordIter' ? over(loop) : Option.match(Option.fromNullishOr(loop), { onNone: () => repeat(clause, scope, context), onSome: count });
        },
        RepeatClause: (clause, _, { scope, context }) => concretize(Array.fromNullishOr(clause.count), scope, context, (from, inside) => repeat(clause, from, inside)),
        CaseClause: (clause, _, { scope, context }) =>
            concretize(
                [...Array.fromNullishOr(clause.word), ...clause.items.flatMap(({ patterns }) => patterns)],
                scope,
                context,
                Effect.fnUntraced(function* (from, inside) {
                    const [, [subject]] = inside.expand(Array.fromNullishOr(clause.word), from);
                    const given = Option.flatMap(Option.fromUndefinedOr(subject), Struct.get('text'));
                    const start = { unmatched: Option.some(from), falling: Option.none<Scope>(), collected: Chunk.empty<Flow>() };
                    const { unmatched, falling, collected } = yield* Effect.reduce(
                        clause.items,
                        () => start,
                        Effect.fnUntraced(function* (held, item) {
                            const verdicts = inside.expand(item.patterns, from)[1].map((pattern) => Option.flatMap(given, (text) => pattern.matches(text)));
                            const entered = Flow.reach(verdicts.every(Option.contains(false)) ? Option.none() : held.unmatched, held.falling);
                            const remaining = verdicts.some(Option.contains(true)) ? Option.none() : held.unmatched;
                            const flow = yield* Option.match(entered, { onNone: () => Effect.succeed(Flow.join([])), onSome: (next) => run(item.stmts, next, inside) });
                            const exited = Flow.reach(flow.zero, flow.nonzero);
                            const isFalling = item.op === CaseOperator.Fallthrough;
                            const isResuming = item.op === CaseOperator.Resume || item.op === CaseOperator.ResumeKorn;
                            return { unmatched: isResuming ? Flow.reach(remaining, exited) : remaining, falling: isFalling ? exited : Option.none(), collected: Chunk.append(held.collected, isFalling || isResuming ? flow.route({ zero: [], nonzero: [] }) : flow) };
                        }),
                    );
                    return Flow.join([...collected, Flow.status(Flow.reach(unmatched, falling))]);
                }),
            ),
        FuncDecl: (declared, _, { stmt, scope, context }) =>
            Effect.succeed(
                Flow.status(
                    Option.some(
                        scope.define(
                            [...Array.fromNullishOr(declared.name), ...declared.names].map(({ value }) => value),
                            declared.body ?? stmt,
                            context.script,
                        ),
                    ),
                ),
            ),
        DeclClause: (clause, _, { stmt, scope, context }) =>
            concretize(
                [clause, ...stmt.redirs],
                scope,
                context,
                (from, inside) => {
                    const flags = clause.args.flatMap(({ name, value }) => (name === null ? Array.fromNullishOr(value) : [])).map(({ parts: [part] }) => (part?.type === 'Lit' ? part.value : ''));
                    const isExported = clause.variant?.value === 'export' || flags.some((flag) => /^-[^\-]*x/v.test(flag));
                    const has = (letters: RegExp) => flags.some((flag) => letters.test(flag));
                    const isLocal = inside.calls.size > 0 && clause.variant?.value !== 'export' && clause.variant?.value !== 'readonly' && !has(/g/v);
                    const empty = from.dialect.isZsh ? Parameter.of('') : Parameter.unset;
                    const blank = has(/a/v) ? Parameter.listed([]) : empty;
                    const after = clause.args.reduce(
                        (held, declared) => {
                            const name = declared.name?.value ?? '';
                            const made = evaluate(declared, isLocal && !declared.append ? held.set(name, blank) : held, inside);
                            const isBlank = isLocal || (has(/a/v) && Option.contains(held.get(name).isEmpty(false, held.dialect), true));
                            const kept = isBlank ? blank : held.get(name);
                            const value = declared.naked ? kept : made.parameter;
                            return declared.name === null ? held : (declared.naked ? held : made.scope).set(name, has(/^[+\-].*[^FGHafghprtx]/v) ? Parameter.unknown(value.origins, has(/A/v)) : value, isExported || held.variables.get(name).exported);
                        },
                        has(/^[^+\-]|^$|[Tn]/v) ? from.havoc() : from,
                    );
                    const invocation = inside.invoke({ stmt, words: [], assigns: [], redirections: redirect(stmt, from, inside) }, from, Invocation.Program.Builtin({ name: clause.variant?.value ?? '' }));
                    return Effect.as(inside.emit(invocation), Flow.status(Option.some(after)));
                },
                ['PWD'],
            ),
        ArithmCmd: (clause, _, site) => compute(clause, [clause.x], site),
        LetClause: (clause, _, site) => compute(clause, clause.exprs, site),
        TestClause: (clause, _, { scope, context }) => concretize([clause], scope, context, (from, inside) => Effect.succeed(Flow.decide(evaluateTest(clause.x, from, inside), from))),
        TimeClause: (clause, _, { scope, context }) => run(Array.fromNullishOr(clause.stmt), scope, context),
        TestDecl: (clause, _, { scope, context }) => run(Array.fromNullishOr(clause.body), scope, context),
        CoprocClause: (clause, _, { scope, context }) => Effect.as(run(Array.fromNullishOr(clause.stmt), scope, context.set({ background: true })), Flow.status(Option.some(scope))),
        TryClause: Effect.fnUntraced(function* (clause, _, { scope, context }) {
            const flow = yield* run(clause.try?.stmts ?? [], scope, context);
            const next = Flow.reach(flow.zero, flow.nonzero, flow.breaks, flow.continues, flow.returns, flow.exits);
            const always = clause.always?.stmts ?? [];
            return always.length === 0 || Option.isNone(next) ? flow : Flow.join([flow.route({ zero: [], nonzero: [] }), yield* run(always, next.value, context)]);
        }),
    }),
);

const analyze = Effect.fnUntraced(function* (script: Script, services: Context['services']): Effect.fn.Return<readonly Invocation[], ShellError> {
    const [, invocations] = yield* (yield* Context.start(script, services)).capture((context) => run(script.tree.syntax.stmts, script.scope, context));
    return invocations;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { analyze };
