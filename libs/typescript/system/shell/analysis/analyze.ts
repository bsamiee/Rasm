import { Array, Effect, Equal, Function, Match, Number, Option, Predicate, Record, String, Struct } from 'effect';
import { BinCmdOperator, BinTestOperator, type CallExpr, type CaseItem, CaseOperator, type Command, type Node, type Stmt, type TestExpr, UnTestOperator, type Word } from 'sh-syntax';
import { runBuiltin } from '#/analysis/builtins';
import { CommandWord } from '#/analysis/command-word';
import { Context } from '#/analysis/context';
import { Flow } from '#/analysis/flow';
import { Invocation } from '#/analysis/invocation';
import type { ShellError } from '#/errors';
import type { Expansion } from '#/evaluation/expansion';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import type { Scope } from '#/evaluation/scope';
import { Dialect } from '#/syntax/dialect';
import type { Script } from '#/syntax/script';
import { Tree } from '#/syntax/tree';

// --- [VALUES] --------------------------------------------------------------------------

const settling: ReadonlySet<Command['type'] | undefined> = new Set(['CallExpr', 'DeclClause', 'TestClause', 'ArithmCmd', 'LetClause', 'Subshell']);
const pipes: ReadonlySet<BinCmdOperator> = new Set([BinCmdOperator.Pipe, BinCmdOperator.PipeAll]);
const remoteShell = Dialect.of('sh');
const unnamed = Invocation.Program.Unknown({ origin: Origin.Command({ name: Option.none() }) });

// --- [TYPES] ---------------------------------------------------------------------------

type Step = (scope: Scope, context: Context) => Effect.Effect<Flow, ShellError>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STEPS]

const pass: Step = (scope) => Effect.succeed(Flow.succeed(scope));
const keep: Step = (scope) => Effect.succeed(Flow.of('returns', scope).land('returns'));
const sequence =
    (steps: readonly Step[]): Step =>
    (scope, context) =>
        Effect.reduce(
            steps,
            () => Flow.of('zero', scope),
            (flow, step) => flow.route({ zero: ['zero', 'nonzero'], nonzero: [] }).branch({ zero: (next) => step(next, context) }),
        );
const branch =
    <C extends 'zero' | 'nonzero'>(condition: Step, arms: Record.ReadonlyRecord<C, Step>): Step =>
    (scope, context) =>
        Effect.flatMap(condition(scope, context.with({ guarded: true })), (flow) => flow.branch(Record.map(arms, (arm) => (next: Scope) => arm(next, context))));
const alter =
    (step: Step, change: (flow: Flow, scope: Scope) => Flow, within: (context: Context) => Context = Function.identity): Step =>
    (scope, context) =>
        Effect.map(step(scope, within(context)), (flow) => change(flow, scope));
const negate = (step: Step): Step =>
    alter(
        step,
        (flow) => flow.negate(),
        (context) => context.with({ guarded: true }),
    );
const chain = (op: BinCmdOperator | BinTestOperator, left: Step, right: Step): Step => (op === BinCmdOperator.AndStmt ? branch(left, { zero: right }) : branch(left, { nonzero: right }));
const subshell = (step: Step): Step =>
    alter(
        step,
        (flow, outer) => flow.contain(outer),
        (context) => context.with({ breakable: false }).enter(Invocation.EvaluationContext.Subshell()),
    );
const run = (stmts: readonly (Stmt | null)[]): Step => sequence(stmts.flatMap(Array.fromNullishOr).map(perform));

// --- [WORDS]

const concretize =
    (nodes: readonly (Node | null)[], step: Step, read: readonly string[] = []): Step =>
    (scope, context) =>
        Effect.gen(function* () {
            const reads = nodes.flatMap(Array.fromNullishOr).map(context.script.tree.reads);
            const substitutions = reads.flatMap(Struct.get('substitutions'));
            const printers = yield* Effect.forEach(
                substitutions,
                Effect.fnUntraced(function* (body) {
                    const opened = context.enter(Invocation.EvaluationContext.Substitution()).set({ stage: Option.none() });
                    const [, found] = yield* opened.with({ guarded: scope.dialect.isBash, breakable: false }).capture((inside) => run(body.stmts)(scope, inside));
                    yield* context.emit(...found);
                    return [body, Array.dedupe(flatten(found).flatMap(({ inner, label }) => (inner.length === 0 ? [label] : [])))] as const;
                }),
            );
            const inside = substitutions.length === 0 ? context : context.with({ programs: new Map([...context.programs, ...printers]) });
            const scopes = yield* context.alternatives(scope, ['HOME', 'IFS', ...read, ...reads.flatMap(Struct.get('names'))]);
            return Flow.join(yield* Effect.forEach(scopes, (single) => step(single, inside)));
        });
const decides = (node: Parameters<Script['calculate']>[0], clause: Node): Step =>
    concretize([clause], (scope, context) => {
        const verdict = context.calculate(node, scope);
        return Effect.succeed(Flow.decide(verdict.truth, verdict.scope));
    });
const test = (expression: TestExpr | null): Step =>
    Match.value(expression).pipe(
        Match.withReturnType<Step>(),
        Match.when({ type: 'ParenTest' }, ({ x }) => test(x)),
        Match.when({ type: 'UnaryTest', op: UnTestOperator.TsNot }, ({ x }) => negate(test(x))),
        Match.when({ type: 'BinaryTest', op: Match.is(BinTestOperator.AndTest, BinTestOperator.OrTest) }, ({ op, x, y }) => chain(op, test(x), test(y))),
        Match.when({ type: 'Word' }, (word) => matches([word], (expansion) => Option.map(expansion.text, String.isNonEmpty))),
        Match.when(null, () => pass),
        Match.orElse((leaf) => decides(leaf, leaf)),
    );
const matches = (words: readonly Word[], holds: (expansion: Expansion) => Option.Option<boolean>): Step =>
    concretize(words, (scope, context) => {
        const [after, expansions] = context.expand(words, scope);
        const verdicts = expansions.map(holds);
        return Effect.succeed(Flow.decide(verdicts.some(Option.contains(true)) ? Option.some(true) : Option.map(Option.all(verdicts), () => false), after));
    });

// --- [LOOPS]

const loop =
    (clause: Extract<Command, { readonly do: readonly Stmt[] }>, condition: (round: Option.Option<number>) => Step, { advance = Function.identity, after = Function.identity }: { readonly advance?: (round: number) => number; readonly after?: (scope: Scope, context: Context) => Scope } = {}): Step =>
    (scope, context) => {
        const inside = context.loop(clause, false);
        const texts = new Set([...scope.texts, ...context.script.texts(clause)]);
        const turn = (head: Scope, round: Option.Option<number>, last: { readonly entered: Option.Option<Scope>; readonly left: Flow }): Effect.Effect<Flow, ShellError> =>
            Effect.gen(function* () {
                const tested = yield* condition(round)(head, context.loop(clause, true));
                const isKnown = !(yield* inside.isSpent) && Option.isSome(round) && (Option.isNone(tested.zero) || Option.isNone(tested.nonzero));
                const done = Option.match(tested.nonzero, { onNone: () => Flow.none, onSome: (unmet) => Flow.of('breaks', unmet.exited(head.status)) });
                const isRepeated = Equal.equals(tested.zero, last.entered);
                const flow = isRepeated ? last.left : yield* tested.route({ nonzero: [] }).branch({ zero: (met) => run(clause.do)(met, inside) });
                const left = Flow.join([done, flow.route({ zero: [], nonzero: [], continues: [] })]);
                const again = Option.map(flow.reach('zero', 'nonzero', 'continues'), (next) => after(next, inside));
                const next = isKnown ? again : Option.map(again, (joined) => head.widen(head.join(joined), texts));
                const following = isKnown ? Option.map(round, advance) : Option.none();
                const isDone = Option.isNone(next) || (isRepeated && Equal.equals(following, round));
                const rest = isDone ? Flow.none : yield* turn(next.value, following, { entered: tested.zero, left: flow });
                return isKnown || isDone ? Flow.join([left, rest]) : rest;
            });
        return Effect.map(turn(scope.exited(Parameter.of('0')), Option.some(0), { entered: Option.none(), left: Flow.none }), (flow) => flow.land('breaks'));
    };
const rounds =
    (count: Option.Option<number>, bind: (scope: Scope, round: Option.Option<number>) => Scope = Function.identity) =>
    (round: Option.Option<number>): Step =>
    (scope) => {
        const { zero, nonzero } = Flow.decide(
            Option.zipWith(round, count, (at, all) => at < all),
            scope,
        );
        return Effect.succeed(new Flow({ ...Flow.none, zero: Option.map(zero, (met) => bind(met, round)), nonzero }));
    };

// --- [STATEMENTS]

const perform =
    (stmt: Stmt): Step =>
    (scope, context) => {
        const { cmd, redirs, negated } = stmt;
        const isDetached = Tree.isAsynchronous(stmt);
        const isGuarded = context.guarded || negated;
        const placed = (isDetached ? context.set({ background: true, stdin: Invocation.Stdin.Closed() }) : context).with({ guarded: isGuarded });
        const step = cmd === null ? pass : dispatch(cmd, stmt);
        const redirected: Step = Effect.fnUntraced(function* (from, inside) {
            const redirections = inside.redirect(redirs, from);
            const flow = yield* step(from, inside.feed(redirections));
            yield* open(inside, redirections, stmt, from);
            return flow;
        });
        const isOwn = redirs.length === 0 || cmd?.type === 'CallExpr' || cmd?.type === 'DeclClause';
        return Effect.map((isOwn ? step : concretize(redirs, redirected, ['PWD']))(scope, placed), (flow) => {
            const ran = isDetached ? Flow.succeed(scope) : flow;
            const isEnding = !isGuarded && (settling.has(cmd?.type) || (cmd?.type === 'BinaryCmd' && pipes.has(cmd.op))) && Option.exists(ran.nonzero, (failed) => failed.holds('errexit'));
            const left = isEnding ? ran.route({ nonzero: [], exits: ['exits', 'nonzero'] }) : ran;
            return negated ? left.negate() : left;
        });
    };
const open = (context: Context, redirections: Invocation['redirections'], stmt: Stmt, scope: Scope): Effect.Effect<void> => {
    const files = context.invoke({ stmt, words: [], redirections }, scope, Invocation.Program.Shell());
    return redirections.length === 0 ? Effect.void : Effect.andThen(context.emit(files), context.record(files));
};
const stages = (stmt: Stmt): readonly Stmt[] => (stmt.cmd?.type === 'BinaryCmd' && pipes.has(stmt.cmd.op) && !stmt.negated ? [stmt.cmd.x, stmt.cmd.y].flatMap(Array.fromNullishOr).flatMap(stages) : [stmt]);
const pipe =
    (steps: readonly Stmt[], { start }: Command): Step =>
    (scope, context) =>
        Effect.map(
            Effect.forEach(steps, (stage, index) => {
                const pipeline = context.script.tree.sourceIndex(start);
                const stdin = index === 0 ? context.at.stdin : Invocation.Stdin.Piped({ pipeline, index: index - 1 });
                return perform(stage)(scope, context.with({ breakable: false, guarded: context.guarded || settling.has(stage.cmd?.type) }).set({ stage: Option.some({ pipeline, index, count: steps.length }), stdin }));
            }),
            (flows) => {
                const last = flows.at(-1) ?? Flow.either(scope);
                const ended = scope.dialect.options.lastpipe ? last : last.contain(scope);
                const others = flows.slice(0, -1).map((flow) => flow.contain(scope));
                const isPassing = !scope.holds('pipefail') || others.every(({ zero }) => Option.isSome(zero));
                const isFailing = scope.dialects.some(({ options }) => options.pipefail) && others.some(({ nonzero }) => Option.isSome(nonzero));
                return Flow.join([isPassing ? ended : ended.route({ zero: [], nonzero: ['zero', 'nonzero'] }), ...(isFailing ? [Flow.fail(scope)] : [])]);
            },
        );

// --- [NESTING]

const flatten = (invocations: readonly Invocation[]): readonly Invocation[] => invocations.flatMap((invocation) => [invocation, ...flatten(invocation.inner)]);
const nest = Effect.fnUntraced(function* (invocation: Invocation, scope: Scope, context: Context): Effect.fn.Return<Invocation, ShellError> {
    const { arguments: args, stdin, words } = invocation;
    const name = Option.getOrElse(invocation.name, () => '');
    const isMoved = args.collect('directory').length > 0;
    const given = invocation.assigns.reduce((from, { name: key, value }) => from.set(key, value.parameter, true), scope);
    const cleared = Option.match(args.cleared, { onNone: () => given, onSome: (value) => given.clear(value) });
    const entered = isMoved || Option.isSome(args.host) ? cleared.set('PWD', isMoved ? Parameter.from(args.folder.text) : Parameter.unknown()) : cleared;
    const environment = args.environment.reduce((from, [key, value]) => from.set(key, value, true), entered);
    const remote = Option.orElse(Option.map(args.host, Struct.get('field')), () => context.remote);
    const inside = context.with({ remote }).enter(Invocation.EvaluationContext.Wrapper({ name })).set({ stage: Option.none(), background: false });
    const isFed = Option.exists(args.input, ({ roles }) => roles.includes('command'));
    const wrapped = inside.set({ stdin: isFed ? Invocation.Stdin.Closed() : stdin });
    const commands = yield* Effect.forEach(args.commands, (command) => {
        const parts = { stmt: invocation.stmt, words: command, redirections: invocation.redirections };
        return Option.match(Option.flatMap(Array.head(command), Struct.get('text')), {
            onNone: () => Effect.succeed(wrapped.invoke(parts, entered, unnamed)),
            onSome: (written) => Effect.flatMap(context.services.programs(basename(written)), (usage) => nest(wrapped.invoke(parts, entered, Invocation.Program.External({ name: basename(written) }), usage), environment, wrapped)),
        });
    });
    const shell = Option.getOrElse(Option.flatMap(Array.head(words), Struct.get('text')), () => name);
    const bodies = yield* Effect.forEach(
        args.sources,
        Effect.fnUntraced(function* ({ from, isShell, zero, operands }) {
            const dialect = Option.isSome(remote) ? Option.some(remoteShell) : yield* context.services.probe(isShell ? shell : 'sh', context.script.dialect.environment);
            const read = Match.valueTags(from, {
                Text: ({ text }) => ({ source: Effect.succeed(text), frames: [], stdin }),
                File: ({ path }) => ({ source: inside.fetch(path), frames: framesOf(path), stdin }),
                Input: () => (stdin._tag === 'Text' ? { source: Effect.succeed(stdin.text), frames: [], stdin: Invocation.Stdin.Text({ text: Option.none() }) } : { source: Effect.succeedNone, frames: [], stdin }),
            });
            const opened = yield* inside.open(yield* read.source, dialect);
            return yield* Effect.transposeOption(
                Option.map(opened, (body) => {
                    const { scope: started, tree } = body.script;
                    const switched = isShell ? started.configure(Dialect.switches(words.slice(1).map((word) => Option.getOrElse(word.text, () => ''))).flat()) : started;
                    const called = Option.getOrElse(Option.flatMap(zero, Struct.get('text')), () => started.name);
                    const own = environment.enter(switched, CommandWord.positional(operands), called);
                    const fresh = body
                        .with({ aliased: new Set(), guarded: false, breakable: false, called: false })
                        .enter(...read.frames)
                        .set({ stdin: read.stdin });
                    return Effect.map(
                        fresh.capture((deeper) => run(tree.syntax.stmts)(own, deeper)),
                        ([, found]) => found,
                    );
                }),
            );
        }),
    );
    return new Invocation({ ...invocation, inner: [...commands, ...Array.getSomes(bodies).flat()], opaque: invocation.opaque || bodies.some(Option.isNone) });
});
const basename = (program: string) => program.slice(program.lastIndexOf('/') + 1);
const framesOf = ({ text }: Field) => Option.toArray(text).map((path) => Invocation.EvaluationContext.File({ path }));

// --- [CALLS]

type Call = (invocation: Invocation, scope: Scope, context: Context) => Effect.Effect<Flow, ShellError>;
const spawn: Call = Effect.fnUntraced(function* (invocation, scope, context) {
    const { printed, flow } = Option.match(
        Option.filter(invocation.name, () => invocation.program._tag === 'Builtin'),
        { onNone: () => ({ printed: Option.none(), flow: Flow.either(scope) }), onSome: (name) => runBuiltin(name, invocation, scope, context) },
    );
    const nested = yield* nest(invocation, scope, context);
    yield* Effect.andThen(context.record(invocation, printed), context.emit(nested));
    return flow;
});
const chdir: Call = Effect.fnUntraced(function* (invocation, scope, context) {
    const named = Option.filter(invocation.args, (args) => args.length <= 1 && !args.some(String.startsWith('-')));
    const target = Option.flatMap(named, ([directory]) => Option.orElse(Option.fromUndefinedOr(directory), () => scope.get('HOME').text));
    const base = Option.exists(target, String.startsWith('/')) ? Option.some('/') : scope.get('PWD').text;
    const moved = Option.flatMap(Option.all([target, base]), ([directory, from]) => Field.known(directory).resolve(Field.known(from)).text);
    const isEntered = Option.isSome(moved) && Option.isNone(context.remote) && (yield* context.services.directory(moved.value));
    yield* context.emit(invocation);
    const entered = Flow.succeed(scope.set('OLDPWD', scope.get('PWD')).set('PWD', Parameter.from(moved)));
    return isEntered ? entered : Flow.join([entered, Flow.fail(scope)]);
});
const include: Call = Effect.fnUntraced(function* (invocation, scope, context) {
    const [file] = invocation.arguments.files;
    const opened = file === undefined ? Option.none() : yield* context.open(yield* context.fetch(file.path), Option.some(context.script.dialect));
    yield* context.emit(new Invocation({ ...invocation, opaque: Option.isNone(opened) }));
    const operands = file?.operands ?? [];
    const enter = (body: Context) => run(body.script.tree.syntax.stmts)(operands.length === 0 ? scope : scope.position(CommandWord.positional(operands)), body.with({ called: true }).enter(...(file === undefined ? [] : framesOf(file.path))));
    const flow = yield* Option.match(opened, { onNone: () => Effect.succeed(Flow.either(scope.havoc())), onSome: enter });
    return flow.land('returns').map((after) => (operands.length === 0 || Option.isNone(opened) ? after : after.position(scope.positional)));
});
const evaluate = (enter: (scope: Scope) => Scope, leave: (flow: Flow, scope: Scope) => Flow): Call =>
    Effect.fnUntraced(function* (invocation, scope, context) {
        const source = Array.match(invocation.arguments.sources, { onEmpty: () => Option.some(''), onNonEmpty: ([{ from }]) => (from._tag === 'Text' ? from.text : Option.none()) });
        const opened = yield* context.open(source, Option.some(context.script.dialect));
        const unread = context.invoke({ ...invocation, words: [], assigns: [] }, scope, Invocation.Program.Unknown({ origin: Origin.Script() }));
        yield* context.emit(invocation, ...(Option.isNone(opened) ? [unread] : []));
        const flow = yield* Option.match(opened, { onNone: () => Effect.succeed(Flow.either(scope.havoc())), onSome: (body) => run(body.script.tree.syntax.stmts)(enter(scope), body.enter(Invocation.EvaluationContext.Eval())) });
        return leave(flow, scope);
    });
const select: Call = Effect.fnUntraced(function* (invocation, scope, context) {
    const [words = []] = invocation.arguments.commands;
    const name = Option.getOrElse(Option.flatMap(Array.head(words), Struct.get('text')), () => '');
    const usage = yield* context.services.programs(name);
    const inner = context.invoke({ ...invocation, words }, scope, Invocation.Program.Builtin({ name }), usage);
    const captured = context.capture((inside) => callBuiltin(name)(inner, scope, inside)).pipe(Effect.tap(([, found]) => context.emit(new Invocation({ ...invocation, inner: found }))));
    return yield* context.script.dialect.builtins.has(name) ? Effect.map(captured, ([flow]) => flow) : spawn(invocation, scope, context);
});
const calls: Record.ReadonlyRecord<string, Call> = {
    cd: chdir,
    chdir,
    pushd: (invocation, scope, context) => (Option.exists(invocation.args, Predicate.isTupleOf(1)) ? chdir : spawn)(invocation, scope, context),
    builtin: select,
    command: select,
    source: include,
    '.': include,
    eval: evaluate(Function.identity, Function.identity),
    trap: evaluate(
        (scope) => scope.havoc(),
        (_, scope) => Flow.succeed(scope),
    ),
};
const callBuiltin = (name: string): Call => Option.getOrElse(Record.get(calls, name), () => spawn);
const call = Effect.fnUntraced(function* (name: string, command: Parameters<Context['invoke']>[0], scope: Scope, context: Context): Effect.fn.Return<Flow, ShellError> {
    const isBuiltin = context.script.dialect.builtins.has(name);
    const short = isBuiltin ? name : basename(name);
    const usage = yield* context.services.programs(short);
    const program = isBuiltin ? Invocation.Program.Builtin({ name }) : Invocation.Program.External({ name: short });
    const flows = yield* Effect.forEach(
        scope.functions.get(name),
        Option.match({
            onNone: () => (isBuiltin ? callBuiltin(name) : spawn)(context.invoke(command, scope, program, usage), scope, context),
            onSome: ({ body, script }) => {
                const isRecursive = context.calls.has(body);
                const inside = context.with({ script, calls: new Set([...context.calls, body]), breakable: false, called: true }).enter(Invocation.EvaluationContext.Function({ name }));
                const called = Effect.map(perform(body)(scope.call(CommandWord.positional(command.words.slice(1))), inside), (flow) => flow.land('returns').map((after) => after.return(scope)));
                const kind = isRecursive ? Invocation.Program.Unknown({ origin: Origin.Recursion() }) : Invocation.Program.Function({ name });
                return Effect.andThen(context.emit(context.invoke(command, scope, kind)), isRecursive ? Effect.succeed(Flow.either(scope.havoc())) : called);
            },
        }),
    );
    return Flow.join(flows);
});

// --- [COMMANDS]

const execute = (expr: CallExpr, stmt: Stmt): Step =>
    concretize(
        [expr, ...stmt.redirs],
        Effect.fnUntraced(function* (from, inside) {
            const { scope: read, words, isFailed } = inside.words(expr.args, from);
            const [after, assigned] = Array.mapAccum(expr.assigns, read, (scope, assign) => {
                const made = inside.assign(assign, scope);
                const isExported = scope.dialect.options.allexport || scope.variables.get(made.name).exported;
                return [words.length === 0 ? made.scope.set(made.name, made.apply(made.scope.get(made.name)), isExported) : made.scope, made];
            });
            const redirections = inside.redirect(stmt.redirs, from);
            const fed = inside.feed(redirections);
            const command = { stmt, words, assigns: assigned.map(({ name, word }) => ({ name, value: word })), redirections };
            const isSubstituted = expr.assigns.some((assign) => inside.script.tree.reads(assign).substitutions.length > 0);
            const guess = Effect.suspend(() => {
                const invocation = fed.invoke(command, after, unnamed);
                return Effect.as(Effect.andThen(fed.emit(invocation), fed.record(invocation)), Flow.either(after.havoc()));
            });
            const named = Option.match(Option.flatMap(Array.head(words), Struct.get('text')), { onNone: () => guess, onSome: (name) => call(name, command, after, fed) });
            const assigns = Effect.as(open(fed, redirections, stmt, after), isSubstituted ? Flow.either(after) : Flow.succeed(after));
            return isFailed || assigned.some(Struct.get('isFailed')) ? Flow.of('exits', after) : yield* words.length === 0 ? assigns : named;
        }),
        ['PWD', 'OLDPWD'],
    );
const unalias =
    (expr: CallExpr, stmt: Stmt): Step =>
    (scope, context) => {
        const { dialect, tree, source } = context.script;
        const found = expr.args.flatMap(({ parts: [part, ...others], start, end }, at) => {
            const isPlain = part?.type === 'Lit' && others.length === 0 && !part.value.includes('\\') && !context.aliased.has(part.value);
            return isPlain ? Option.toArray(Option.map(dialect.alias(part.value, at === 0 && expr.assigns.length === 0), (written) => ({ name: part.value, written, start: tree.sourceIndex(start), end: tree.sourceIndex(end) }))) : [];
        });
        const start = stmt.redirs.reduce((from, redirection) => Math.min(from, tree.start(redirection)), tree.start(expr));
        const [rest, pieces] = Array.mapAccum(found, start, (from, item) => [item.end, `${source.slice(from, item.start)}${item.written}`]);
        const written = `${pieces.join('')}${source.slice(rest, tree.bodyEnd(stmt))}`;
        const aliased = new Set([...context.aliased, ...found.map(Struct.get('name'))]);
        const parsed = found.length === 0 ? Effect.succeedNone : Effect.option(context.services.parse(written, dialect));
        return Effect.flatMap(parsed, Option.match({ onNone: () => execute(expr, stmt)(scope, context), onSome: (script) => run(script.tree.syntax.stmts)(scope, context.with({ script, aliased })) }));
    };
const declare = ({ variant, args }: Extract<Command, { readonly type: 'DeclClause' }>, stmt: Stmt): Step => {
    const name = variant?.value ?? '';
    return concretize(
        [...args, ...stmt.redirs],
        Effect.fnUntraced(function* (from, inside) {
            const [after, declared] = Array.mapAccum(args, from, (scope, arg) => {
                const made = inside.assign(arg, scope);
                const plain = inside.words(arg.name === null ? Array.fromNullishOr(arg.value) : [], scope);
                return arg.name === null ? [plain.scope, plain.words.map((word) => ({ word, assignments: [] }))] : [made.scope, [{ word: made.word.after(made.naked ? made.name : `${made.name}=`), assignments: [made] }]];
            });
            const words = declared.flat();
            const command = { stmt, words: [CommandWord.of(name), ...words.map(Struct.get('word'))], redirections: inside.redirect(stmt.redirs, from) };
            const invocation = inside.invoke(command, from, Invocation.Program.Builtin({ name }), yield* inside.services.programs(name));
            yield* Effect.andThen(inside.emit(invocation), inside.record(invocation));
            return runBuiltin(name, invocation, after, inside, new Map(words.flatMap(({ word, assignments }) => assignments.map((made) => [word, made] as const)))).flow;
        }),
        ['PWD'],
    );
};
const choose = (word: Word | null, [item, ...rest]: readonly CaseItem[], otherwise = pass): Step => {
    const meets = (patterns: readonly Word[]) =>
        concretize([word], (scope, context) => {
            const [, [subject]] = context.expand(Array.fromNullishOr(word), scope);
            return matches(patterns, (pattern) => Option.flatMap(subject?.text ?? Option.none(), (text) => pattern.matches(text)))(scope, context);
        });
    return item === undefined ? otherwise : branch(meets(item.patterns), { zero: take(word, item, rest), nonzero: choose(word, rest, otherwise) });
};
const take = (word: Word | null, { op, stmts }: CaseItem, rest: readonly CaseItem[]): Step => {
    const [next, ...others] = rest;
    const fallen = next === undefined ? keep : take(word, next, others);
    return op === CaseOperator.Break ? run(stmts) : sequence([run(stmts), op === CaseOperator.Fallthrough ? fallen : choose(word, rest, keep)]);
};
const iterate = (clause: Extract<Command, { readonly type: 'ForClause' }>): Step => {
    const { loop: over, select: isMenu } = clause;
    const each = ({ name, names, inPos, items }: Extract<typeof over, { readonly type: 'WordIter' }>) => {
        const variables = Array.dedupe([...Array.fromNullishOr(name), ...names].map(({ value }) => value));
        return concretize(items, (from, inside) => {
            const { words } = inside.words(items, from);
            const isListed = items.length > 0 || inPos.line > 0;
            const origins = isListed ? words.flatMap(({ field }) => Array.fromIterable(field.origins)) : from.get('@').origins;
            const listed = isListed ? CommandWord.positional(words) : from.positional;
            const groups = isMenu ? Option.none() : Option.map(listed, Array.chunksOf(Math.max(variables.length, 1)));
            const bind = (scope: Scope, round: Option.Option<number>) => {
                const group = Option.zipWith(groups, round, (all, at) => all[at] ?? []);
                return variables.reduce((bound, variable, at) => bound.set(variable, Option.match(group, { onNone: () => Parameter.unknown(origins), onSome: (given) => given[at] ?? Parameter.of('') })), scope);
            };
            return loop(clause, rounds(Option.map(groups, Array.length), bind), { advance: Number.increment })(from, inside);
        });
    };
    const counted = ({ init, cond, post }: Extract<typeof over, { readonly type: 'CStyleLoop' }>) =>
        concretize([over], (scope, context) =>
            loop(
                clause,
                () => (head, inside) => {
                    const verdict = inside.calculate(cond, head);
                    return Effect.succeed(Flow.decide(cond === null ? Option.some(true) : verdict.truth, verdict.scope));
                },
                { after: (next, inside) => inside.calculate(post, next).scope },
            )(context.calculate(init, scope).scope, context),
        );
    return Match.value(over).pipe(
        Match.withReturnType<Step>(),
        Match.when({ type: 'WordIter' }, each),
        Match.when({ type: 'CStyleLoop' }, counted),
        Match.orElse(() => loop(clause, rounds(Option.none()))),
    );
};
const dispatch = (command: Command, stmt: Stmt): Step =>
    Match.value(command).pipe(
        Match.withReturnType<Step>(),
        Match.discriminatorsExhaustive('type')({
            CallExpr: (expr) => unalias(expr, stmt),
            DeclClause: (clause) => declare(clause, stmt),
            Block: ({ stmts }) => run(stmts),
            Subshell: ({ stmts }) => subshell(run(stmts)),
            BinaryCmd: (binary) => (pipes.has(binary.op) ? pipe([binary.x, binary.y].flatMap(Array.fromNullishOr).flatMap(stages), binary) : chain(binary.op, run([binary.x]), run([binary.y]))),
            IfClause: (clause) => branch(run(clause.cond), { zero: run(clause.then), nonzero: clause.else === null ? pass : dispatch(clause.else, stmt) }),
            WhileClause: (clause) => loop(clause, () => (clause.until ? negate(run(clause.cond)) : run(clause.cond))),
            ForClause: iterate,
            RepeatClause: (clause) => concretize([clause.count], (scope, context) => loop(clause, rounds(Option.map(context.calculate(clause.count, scope).text, Number.Number)), { advance: Number.increment })(scope, context)),
            CaseClause: ({ word, items }) => choose(word, items),
            FuncDecl:
                ({ name, names, body }) =>
                (scope, context) =>
                    Effect.succeed(
                        Flow.succeed(
                            scope.define(
                                [...Array.fromNullishOr(name), ...names].map(({ value }) => value),
                                body ?? stmt,
                                context.script,
                            ),
                        ),
                    ),
            ArithmCmd: (clause) => decides(clause.x, clause),
            LetClause: ({ exprs }) => sequence(exprs.map((expression) => decides(expression, expression))),
            TestClause: ({ x }) => test(x),
            TimeClause: (clause) => run([clause.stmt]),
            TestDecl: ({ body }) => subshell(run([body])),
            CoprocClause: (clause) =>
                alter(
                    run([clause.stmt]),
                    (_, scope) => Flow.succeed(scope),
                    (context) => context.set({ background: true }),
                ),
            TryClause:
                ({ try: tried, always }) =>
                (scope, context) =>
                    Effect.flatMap(run(tried?.stmts ?? [])(scope, context), (flow) => {
                        const every = flow.reach('zero', 'nonzero', 'breaks', 'continues', 'returns', 'exits');
                        return always === null || Option.isNone(every) ? Effect.succeed(flow) : Effect.map(run(always.stmts)(every.value, context), (ended) => Flow.join([flow.route({ zero: [], nonzero: [] }), ended]));
                    }),
        }),
    );

const analyze = Effect.fnUntraced(function* (script: Script, services: Context['services']) {
    const [flow, invocations] = yield* (yield* Context.start(script, services)).capture((context) => run(script.tree.syntax.stmts)(script.scope, context));
    return { invocations: flatten(invocations), after: flow.reach('zero', 'nonzero', 'returns') };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { analyze };
