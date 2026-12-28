import { Array, Chunk, Effect, Function, Match, Number, Option, Predicate, Record, String, Struct, UndefinedOr } from 'effect';
import { BinCmdOperator, BinTestOperator, type BinaryCmd, type CallExpr, CaseOperator, type Command, type Node, type Stmt, type TestExpr, UnTestOperator, type Word } from 'sh-syntax';
import { CommandWord } from '#/analysis/command-word';
import { AnalysisContext } from '#/analysis/context';
import { ControlFlow } from '#/analysis/control-flow';
import { Invocation } from '#/analysis/invocation';
import { runBuiltin } from '#/analysis/run-builtin';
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

const errexitCommands: ReadonlySet<Command['type'] | undefined> = new Set(['CallExpr', 'DeclClause', 'TestClause', 'ArithmCmd', 'LetClause', 'Subshell']);
const pipes: ReadonlySet<BinCmdOperator> = new Set([BinCmdOperator.Pipe, BinCmdOperator.PipeAll]);
const special: ReadonlySet<string> = new Set([':', '.', 'break', 'continue', 'eval', 'exec', 'exit', 'export', 'readonly', 'return', 'set', 'shift', 'times', 'trap', 'unset']);
const remoteShell = Dialect.of('sh');
const unknownProgram: Invocation['program'] = { _tag: 'Unknown', origin: Origin.Command({ name: Option.none() }) };

// --- [TYPES] ---------------------------------------------------------------------------

type Step<Args extends readonly unknown[] = []> = (context: AnalysisContext, ...args: Args) => Effect.Effect<ControlFlow, ShellError>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const analyze = Effect.fnUntraced(function* (script: Script, services: AnalysisContext['services'], state: AnalysisContext['state']): Effect.fn.Return<{ readonly invocations: readonly Invocation[]; readonly after: Option.Option<AnalysisContext['state']> }, ShellError> {
    const started = yield* AnalysisContext.start(script, services, substitute, state);
    const [flow, invocations] = yield* started.capture(run(script.tree.syntax.stmts));
    return { invocations: flatten(invocations), after: Option.map(flow.reach('zero', 'nonzero', 'returns'), Struct.get('state')) };
});

// --- [STEPS]

const abort = (context: AnalysisContext) => Effect.succeed(ControlFlow.of('exits', context.with({ scope: context.scope.withStatus(Scope.failed) })));
const pass: Step = (context) => Effect.succeed(ControlFlow.succeed(context));
const sequence =
    (steps: readonly Step[], ends: Array.NonEmptyReadonlyArray<'zero' | 'nonzero'> = ['zero', 'nonzero']): Step =>
    (context) =>
        Effect.reduce(
            steps,
            () => ControlFlow.of(ends[0], context),
            (flow, step) => flow.follow((next) => step(context.with(next.state)), ...ends),
        );
const branch =
    (condition: Step, zero: Step, nonzero: Step): Step =>
    (context) =>
        Effect.flatMap(condition(context.with({ isErrexitIgnored: true })), (flow) =>
            flow.branch(
                (next) => zero(context.with(next.state)),
                (next) => nonzero(context.with(next.state)),
            ),
        );
const alter =
    (step: Step, change: (flow: ControlFlow, context: AnalysisContext) => ControlFlow, adapt: (context: AnalysisContext) => AnalysisContext = Function.identity): Step =>
    (context) =>
        Effect.map(step(adapt(context)), (flow) => change(flow, context));
const negate = (step: Step): Step =>
    alter(
        step,
        (flow) => flow.negate(),
        (context) => context.with({ isErrexitIgnored: true }),
    );
const chain =
    (op: BinCmdOperator | BinTestOperator, left: Step, right: Step): Step =>
    (context) =>
        Effect.flatMap(left(context.with({ isErrexitIgnored: true })), (flow) => flow.follow((next) => right(context.with(next.state)), op === BinCmdOperator.AndStmt ? 'zero' : 'nonzero'));
const subshell = (step: Step): Step =>
    alter(
        step,
        (flow, outer) => flow.contain(outer),
        (context) => context.detach().enter({ _tag: 'Subshell' }),
    );
const run = (stmts: readonly (Stmt | null)[]): Step => (stmts.length === 0 ? pass : sequence(stmts.flatMap(Array.fromNullishOr).map(perform)));

// --- [WORDS]

const substitute: AnalysisContext['substitute'] = Effect.fnUntraced(function* (context, body) {
    const { scope } = context;
    const current = body.type === 'CmdSubst' && (body.tempFile || body.replyVar);
    const reply = body.type === 'CmdSubst' && body.replyVar;
    const frame = current ? scope.recover().call(scope.positional, reply ? ['REPLY'] : []) : scope.recover();
    const child = context.substitution(body).with({ scope: reply ? frame.unset('REPLY') : frame, isErrexitIgnored: context.isErrexitIgnored || (!current && scope.dialect.isBash), isReturnAllowed: current || context.isReturnAllowed });
    const [flow, invocations] = yield* child.capture(run(body.stmts));
    yield* context.emit(...invocations);
    const labels = Array.dedupe(flatten(invocations).flatMap(({ inner, label }) => (inner.length === 0 ? [label] : [])));
    const after = Option.getOrElse(flow.reach(), () => child);
    const lastSubstitution = body.type === 'CmdSubst' ? after.scope.status : context.lastSubstitution;
    const next = current ? scope.errors.reduce((value, { origin, certain }) => value.fail(origin, certain), after.scope.return(scope).withStatus(scope.status)) : scope;
    const resumed = current ? context.restore(after, reply ? [] : ['1']) : context.inherit(after);
    const text = reply ? Option.map(after.scope.get('REPLY').items, ([value = '']) => value) : Option.none<string>();
    return { context: context.with({ ...resumed.state, scope: next, lastSubstitution }), scope: next, labels, text };
});
const concretize =
    (nodes: readonly (Node | null)[], step: Step, read: readonly string[] = []): Step =>
    (context) => {
        const names = ['HOME', 'IFS', ...read, ...nodes.flatMap(Array.fromNullishOr).flatMap(context.script.tree.reads)];
        return context.alternatives(names).pipe(Effect.flatMap(Effect.forEach(step)), Effect.map(ControlFlow.join));
    };
const decides = (node: Parameters<Script['calculate']>[0], clause: Node): Step => concretize([clause], (context) => Effect.map(context.calculate(node), (verdict) => ControlFlow.decide(verdict.expansion.truth, verdict.context)));
const test = (expression: TestExpr | null): Step =>
    Match.value(expression).pipe(
        Match.withReturnType<Step>(),
        Match.when({ type: 'ParenTest' }, ({ x }) => test(x)),
        Match.when({ type: 'UnaryTest', op: UnTestOperator.TsNot }, ({ x }) => negate(test(x))),
        Match.when({ type: 'BinaryTest', op: Match.is(BinTestOperator.AndTest, BinTestOperator.OrTest) }, ({ op, x, y }) => chain(op, test(x), test(y))),
        Match.when({ type: 'Word' }, (word) => matches(word, (expansion) => Option.map(expansion.text, String.isNonEmpty))),
        Match.when(null, () => pass),
        Match.orElse((leaf) => decides(leaf, leaf)),
    );
const still = (step: Step): Step => alter(step, (flow, { scope }) => flow.map((after, end) => (end === 'zero' || end === 'nonzero' ? after.with({ scope: after.scope.withStatus(scope.status) }) : after)));
const matches = (word: Word, holds: (expansion: Expansion) => Option.Option<boolean>): Step => concretize([word], (context) => Effect.flatMap(context.expand(word), ({ context: after, expansion }) => (Option.isSome(expansion.failed) ? abort(after) : Effect.succeed(ControlFlow.decide(holds(expansion), after)))));

// --- [LOOPS]

const loop =
    (clause: Extract<Command, { readonly do: readonly Stmt[] }>, condition: (round: Option.Option<number>) => Step, after: (context: AnalysisContext) => Effect.Effect<AnalysisContext, ShellError> = Effect.succeed): Step =>
    (context) => {
        const { scope } = context;
        const counts = clause.type === 'RepeatClause' || (clause.type === 'ForClause' && clause.loop?.type === 'WordIter');
        const inside = context.loop(clause, false);
        const testing = context.loop(clause, true);
        const breaks = { _tag: 'breaks', level: inside.loops } as const;
        const continues = { _tag: 'continues', level: inside.loops } as const;
        const continuesTest = !(clause.type === 'WhileClause' && clause.until && (scope.dialect.isBash || scope.dialect.isZsh));
        const body = run(clause.do);
        const thresholds = Function.memoize((initial: Scope) => new Set([...initial.texts, ...context.script.texts(clause)]));
        const runRound = Effect.fnUntraced(function* (head: AnalysisContext, round: Option.Option<number>, last: Option.Option<AnalysisContext>, left: ControlFlow): Effect.fn.Return<ControlFlow, ShellError> {
            const tested = yield* condition(round)(testing.with(head.state));
            const entered = tested.reach('zero');
            const stopped = continuesTest ? tested.reach('nonzero', breaks) : tested.reach('nonzero', breaks, continues);
            const isKnown = Option.exists(round, (index) => index < context.services.maxLoopedCommands) && Option.isSome(entered) && Option.isNone(stopped) && !(yield* inside.isSpent);
            const stop = (ended: AnalysisContext) => (Option.contains(round, 0) ? ControlFlow.succeed(ended) : ControlFlow.fromStatus(ended.with({ scope: ended.scope.withStatus(head.scope.status) })));
            const isCovered = !(counts && Option.isSome(round)) && Option.exists(Option.all([last, entered]), ([before, met]) => before.join(met) === before);
            const bodyFlow = isCovered || Option.isNone(entered) ? ControlFlow.none : yield* body(inside.with(entered.value.state));
            const exits = ControlFlow.join([left, tested.without('zero', 'nonzero', breaks, continues), Option.match(stopped, { onNone: () => ControlFlow.none, onSome: stop }), bodyFlow.without('zero', 'nonzero', continues).settleStatus(breaks)]);
            const repeats = continuesTest ? ControlFlow.join([bodyFlow, tested.without('zero', 'nonzero')]) : bodyFlow;
            const again = repeats.reach('zero', 'nonzero', continues);
            const resume = (next: AnalysisContext) =>
                Effect.flatMap(after(inside.with(next.state)), (ready) => {
                    const nextHead = isKnown ? ready : head.join(ready, thresholds(scope));
                    return nextHead === head && Option.isNone(round) && Option.isNone(entered) ? Effect.succeed(exits) : runRound(nextHead, isKnown ? Option.map(round, Number.increment) : Option.none(), entered, exits);
                });
            return isCovered ? exits : yield* Option.match(again, { onNone: () => Effect.succeed(exits), onSome: resume });
        });
        return runRound(context, Option.some(0), Option.none(), ControlFlow.none);
    };
const rounds =
    (count: Option.Option<number>, bind: (scope: Scope, round: Option.Option<number>) => Scope = Function.identity) =>
    (round: Option.Option<number>): Step =>
    (context) => {
        const { scope } = context;
        const isLeft = Option.zipWith(round, count, (index, total) => index < total);
        const status = Option.isNone(isLeft) ? Parameter.unknown() : scope.status;
        return Effect.succeed(ControlFlow.decide(isLeft, context).route({ zero: (met) => ControlFlow.of('zero', met.with({ scope: bind(met.scope.withStatus(status), round) })) }));
    };

// --- [STATEMENTS]

const enforce =
    (step: Step): Step =>
    (context) =>
        Effect.map(step(context), (flow) => (context.isErrexitIgnored ? flow : flow.route({ nonzero: (failed) => ControlFlow.of(failed.scope.isEnabled('errexit') ? 'exits' : 'nonzero', failed) })));
const perform = (stmt: Stmt): Step => {
    const { cmd, redirs, negated } = stmt;
    const step = cmd === null ? pass : dispatch(cmd, stmt);
    const redirected = concretize(redirs, (context) => redirect(stmt, context, step), ['PWD']);
    const opened: Step = (context) => (cmd?.type === 'CallExpr' || cmd?.type === 'DeclClause' || (redirs.length === 0 && !context.pipeStderr) ? step(context) : redirected(context));
    const settles = errexitCommands.has(cmd?.type) || (cmd?.type === 'BinaryCmd' && pipes.has(cmd.op));
    const checked = settles && !negated ? enforce(opened) : opened;
    const job = negated ? negate(opened) : checked;
    return Tree.isAsynchronous(stmt)
        ? alter(
              job,
              (_, context) => ControlFlow.succeed(context),
              (context) => context.detach().set({ background: true, stdin: { _tag: 'Closed' } }),
          )
        : job;
};
const redirect = Effect.fnUntraced(function* (stmt: Stmt, context: AnalysisContext, invoke: Step<[command: Parameters<AnalysisContext['invoke']>[0]]>, words: Invocation['words'] = []) {
    const { context: opened, redirections, isFailed, restore } = yield* context.redirect(stmt.redirs);
    yield* (isFailed || words.length === 0) && redirections.length > 0 ? opened.emit(opened.invoke({ stmt, words: [], redirections }, { _tag: 'Shell' })) : Effect.void;
    const flow = isFailed ? ControlFlow.decide(Option.some(false), opened) : yield* invoke(opened, { stmt, words, redirections });
    return flow.map(restore);
});
const pipe = (binary: BinaryCmd): Step => {
    const stages = (stmt: Stmt | null, outgoing?: BinCmdOperator): readonly { readonly step: Step; readonly outgoing: BinCmdOperator | undefined }[] =>
        Array.fromNullishOr(stmt).flatMap((node) => (node.cmd?.type === 'BinaryCmd' && pipes.has(node.cmd.op) && !node.negated ? [...stages(node.cmd.x, node.cmd.op), ...stages(node.cmd.y, outgoing)] : [{ step: perform(node), outgoing }]));
    const commands = [...stages(binary.x, binary.op), ...stages(binary.y)];
    const count = commands.length;
    return (context) => {
        const pipeline = context.script.tree.start(binary);
        const executePipeline = (from: Scope) => {
            const { lastpipe, pipefail } = from.dialect.options;
            return Effect.reduce(
                commands,
                () => ControlFlow.succeed(context, from),
                (prior, { step, outgoing }, index) => {
                    const isLast = index + 1 === count;
                    const current = isLast && lastpipe;
                    const outer = context.with({ scope: from }).inherit(Option.getOrElse(prior.reach(), () => context));
                    const stage = (current ? outer : outer.detach()).pipeline({ pipeline, index, count }, outgoing);
                    return Effect.map(step(isLast ? stage : stage.with({ isErrexitIgnored: true })), (flow) => {
                        const ended = current ? flow.map((after) => outer.restore(after, ['0'])) : flow.contain(outer);
                        return pipefail ? ended.route({ zero: (after) => prior.map(({ scope }) => after.with({ scope: after.scope.withStatus(scope.status) })) }) : ended;
                    });
                },
            );
        };
        return Effect.map(Effect.forEach(context.scope.split([]), executePipeline), ControlFlow.join);
    };
};

// --- [NESTING]

const flatten = (invocations: readonly Invocation[]): readonly Invocation[] => invocations.flatMap((invocation) => [invocation, ...flatten(invocation.inner)]);
const nest = Effect.fnUntraced(function* (invocation: Invocation, context: AnalysisContext): Effect.fn.Return<{ readonly invocation: Invocation; readonly context: AnalysisContext }, ShellError> {
    const { scope } = context;
    const { words } = invocation;
    const name = Option.getOrElse(invocation.name, () => '');
    const isMoved = invocation.arguments.collect('directory').length > 0;
    const cleared = Option.match(invocation.arguments.cleared, { onNone: () => scope, onSome: (value) => scope.clear(value) });
    const entered = isMoved || Option.isSome(invocation.arguments.host) ? cleared.set('PWD', isMoved ? Parameter.from(invocation.arguments.folder.text) : Parameter.unknown()) : cleared;
    const environment = invocation.arguments.environment.reduce((from, [key, value]) => from.set(key, value, true), entered);
    const remote = Option.orElse(Option.map(invocation.arguments.host, Struct.get('field')), () => context.remote);
    const inside = context.with({ remote, scope: environment, saved: context.positions }).enter({ _tag: 'Wrapper', name }).set({ stage: Option.none(), background: false });
    const isFed = Option.exists(invocation.arguments.input, ({ roles }) => roles.includes('command'));
    const wrapped = isFed ? inside.set({ stdin: { _tag: 'Closed' } }) : inside;
    const commands = yield* Effect.reduce(
        invocation.arguments.commands,
        () => ({ context: wrapped, inner: Chunk.empty<Invocation>(), opaque: invocation.opaque }),
        Effect.fnUntraced(function* (state, command) {
            const parts = { stmt: invocation.stmt, words: command, redirections: invocation.redirections };
            const result = yield* Option.match(Option.flatMap(Array.head(command), Struct.get('program')), {
                onNone: () => Effect.succeed({ context: state.context, invocation: state.context.invoke(parts, unknownProgram) }),
                onSome: (program) => Effect.flatMap(context.services.findUsage(program), (usage) => nest(state.context.invoke(parts, { _tag: 'External', name: program }, usage), state.context)),
            });
            return { ...state, context: result.context, inner: Chunk.append(state.inner, result.invocation) };
        }),
    );
    const shell = Option.getOrElse(Option.flatMap(Array.head(words), Struct.get('text')), () => name);
    const result = yield* Effect.reduce(
        invocation.arguments.sources,
        () => ({ ...commands, context: inside.inherit(commands.context) }),
        Effect.fnUntraced(function* (state, { from, isShell, commandName, operands }) {
            const dialect = Option.isSome(remote) ? Option.some(remoteShell) : yield* context.services.probe(isShell ? shell : 'sh', context.script.dialect.environment);
            const read = Match.valueTags(from, { Text: ({ text }) => ({ source: Effect.succeed(text), frames: [] }), File: ({ path }) => ({ source: state.context.fetch(path), frames: framesOf(path) }), Input: () => ({ source: state.context.read(), frames: [] }) });
            const source = yield* read.source;
            const current = from._tag === 'Input' ? state.context.consume('0', Option.getOrUndefined(source)?.length) : state.context;
            const opened = yield* current.open(source, dialect);
            return yield* Option.match(opened, {
                onNone: () => Effect.succeed({ ...state, context: current, opaque: true }),
                onSome: Effect.fnUntraced(function* (body) {
                    const { scope: started, tree } = body.script;
                    const switched = isShell ? started.configure(Dialect.switches(words.slice(1).map((word) => Option.getOrElse(word.text, () => ''))).flat()) : started;
                    const called = Option.getOrElse(Option.flatMap(commandName, Struct.get('text')), () => started.name);
                    const innerScope = environment.enter(switched, CommandWord.positional(operands), called);
                    const innerContext = body
                        .with({ scope: innerScope, expandedAliases: new Set(), isErrexitIgnored: false, loops: 0, isReturnAllowed: false })
                        .enter(...read.frames)
                        .set(from._tag === 'Input' ? { stdin: { _tag: 'Closed' } } : {});
                    const [flow, invocations] = yield* innerContext.capture(run(tree.syntax.stmts));
                    return { ...state, context: current.inherit(Option.getOrElse(flow.reach(), () => current)), inner: Chunk.appendAll(state.inner, Chunk.fromIterable(invocations)) };
                }),
            });
        }),
    );
    return { context: context.inherit(result.context), invocation: new Invocation({ ...invocation, inner: Chunk.toReadonlyArray(result.inner), opaque: result.opaque }) };
});
const framesOf = ({ text }: Field): Invocation['contexts'] => Option.toArray(text).map((path) => ({ _tag: 'File', path }));

// --- [CALLS]

const spawn: Step<[Invocation, Parameters<typeof runBuiltin>[3]?]> = Effect.fnUntraced(function* (context, invocation, assignments) {
    const { program } = invocation;
    const nested = invocation.arguments.commands.length + invocation.arguments.sources.length === 0 ? { invocation, context } : yield* nest(invocation, context);
    const scope = program._tag === 'Unknown' ? nested.context.scope.havoc() : nested.context.scope;
    const { printed, flow } = program._tag === 'Builtin' ? yield* runBuiltin(program.name, invocation, nested.context, assignments) : { printed: Option.none<string>(), flow: ControlFlow.unknownStatus(nested.context, scope) };
    const stdout = !nested.invocation.opaque && nested.invocation.arguments.sources.length > 0 ? Option.orElse(printed, () => Option.some('')) : printed;
    yield* context.emit(nested.invocation);
    return flow.map(yield* nested.context.record(invocation, stdout));
});
const chdir: Step<[Invocation]> = Effect.fnUntraced(function* (context, invocation) {
    const { scope } = context;
    const directories = Option.filter(invocation.args, (args) => args.length <= 1 && !args.some(String.startsWith('-')));
    const target = Option.flatMap(directories, ([directory]) => Option.orElse(Option.fromUndefinedOr(directory), () => scope.get('HOME').text));
    const base = Option.exists(target, String.startsWith('/')) ? Option.some('/') : scope.get('PWD').text;
    const folder = Option.flatMap(Option.all([target, base]), ([directory, from]) => Field.known(directory).resolve(Field.known(from)).text);
    const isEntered = Option.isSome(folder) && Option.isNone(context.remote) && (yield* context.services.directory(folder.value));
    yield* context.emit(invocation);
    const entered = ControlFlow.succeed(context, scope.set('OLDPWD', scope.get('PWD')).set('PWD', Parameter.from(folder)));
    return isEntered ? entered : ControlFlow.join([entered, ControlFlow.fail(context)]);
});
const include: Step<[Invocation]> = Effect.fnUntraced(function* (context, invocation) {
    const { scope } = context;
    const [file] = invocation.arguments.files;
    const opened = file === undefined ? Option.none() : yield* context.open(yield* context.fetch(file.path), Option.some(context.script.dialect));
    yield* context.emit(new Invocation({ ...invocation, opaque: Option.isNone(opened) }));
    const operands = file?.operands ?? [];
    const passed = scope.dialect.isPosix ? Option.none() : CommandWord.positional(operands);
    const enter = (body: AnalysisContext) => run(body.script.tree.syntax.stmts)(body.with({ scope: operands.length === 0 ? scope : scope.withPositional(passed), loops: scope.dialect.isZsh ? 0 : context.loops, isReturnAllowed: true }).enter(...(file === undefined ? [] : framesOf(file.path))));
    const flow = yield* Option.match(opened, { onNone: () => Effect.succeed(ControlFlow.unknownStatus(context, scope.havoc())), onSome: enter });
    return flow.settleStatus('returns').map((after) => (operands.length === 0 || Option.isNone(opened) ? after : after.with({ scope: after.scope.withPositional(scope.positional) })));
});
const evaluate = (enter: (scope: Scope) => Scope, leave: (flow: ControlFlow, context: AnalysisContext) => ControlFlow): Step<[Invocation]> =>
    Effect.fnUntraced(function* (context, invocation) {
        const { scope } = context;
        const source = Array.match(invocation.arguments.sources, { onEmpty: () => Option.some(''), onNonEmpty: ([{ from }]) => (from._tag === 'Text' ? from.text : Option.none()) });
        const opened = yield* context.open(source, Option.some(context.script.dialect));
        const unread = context.invoke({ ...invocation, words: [], assigns: [] }, { _tag: 'Unknown', origin: Origin.Script() });
        yield* context.emit(invocation, ...(Option.isNone(opened) ? [unread] : []));
        const flow = yield* Option.match(opened, { onNone: () => Effect.succeed(ControlFlow.unknownStatus(context, scope.havoc())), onSome: (body) => run(body.script.tree.syntax.stmts)(body.with({ scope: enter(scope) }).enter({ _tag: 'Eval' })) });
        return leave(flow, context);
    });
const runNamedBuiltin: Step<[Invocation]> = Effect.fnUntraced(function* (context, invocation) {
    const [words = []] = invocation.arguments.commands;
    const name = Option.getOrElse(Option.flatMap(Array.head(words), Struct.get('text')), () => '');
    const captured = context.capture((inside) => Effect.flatMap(context.services.findUsage(name), (usage) => callBuiltin(name)(inside, inside.invoke({ ...invocation, words }, { _tag: 'Builtin', name }, usage))));
    return yield* context.script.dialect.builtins.has(name) ? Effect.flatMap(captured, ([flow, inner]) => Effect.as(context.emit(new Invocation({ ...invocation, inner })), flow)) : spawn(context, invocation);
});
const calls: Record.ReadonlyRecord<string, Step<[Invocation]>> = {
    cd: chdir,
    chdir,
    pushd: (context, invocation) => (Option.exists(invocation.args, Predicate.isTupleOf(1)) ? chdir : spawn)(context, invocation),
    builtin: runNamedBuiltin,
    command: runNamedBuiltin,
    source: include,
    '.': include,
    eval: evaluate(Function.identity, Function.identity),
    trap: evaluate(
        (scope) => scope.havoc(),
        (_, context) => ControlFlow.succeed(context),
    ),
};
const callBuiltin = (name: string): Step<[Invocation]> => Option.getOrElse(Record.get(calls, name), () => spawn);
const call = Effect.fnUntraced(function* (name: string, command: Parameters<AnalysisContext['invoke']>[0], context: AnalysisContext): Effect.fn.Return<ControlFlow, ShellError> {
    const { scope } = context;
    const { dialect } = scope;
    const isBuiltin = context.script.dialect.builtins.has(name);
    const short = isBuiltin ? name : Option.getOrElse(Option.flatMap(Array.head(command.words), Struct.get('program')), () => name);
    const usage = yield* context.services.findUsage(short);
    const program: Invocation['program'] = isBuiltin ? { _tag: 'Builtin', name } : { _tag: 'External', name: short };
    const lent = dialect.isZsh ? [] : (command.assigns ?? []).map((assigned) => assigned.name);
    const flows = yield* Effect.forEach(
        scope.functions(name),
        Option.match({
            onNone: () => (isBuiltin ? callBuiltin(name) : spawn)(context, context.invoke(command, program, usage)),
            onSome: ({ body, script }) => {
                const isRecursive = context.calls.has(body);
                const inside = context.with({ script, calls: new Set([...context.calls, body]), loops: dialect.isZsh ? context.loops : 0, isReturnAllowed: true }).enter({ _tag: 'Function', name });
                const called = Effect.map(perform(body)(inside.with({ scope: scope.call(CommandWord.positional(command.words.slice(1)), lent) })), (flow) => flow.settleStatus('returns').map((after) => after.with({ scope: after.scope.return(scope) })));
                const kind: Invocation['program'] = isRecursive ? { _tag: 'Unknown', origin: Origin.Recursion() } : { _tag: 'Function', name };
                return Effect.andThen(context.emit(context.invoke(command, kind)), isRecursive ? Effect.succeed(ControlFlow.unknownStatus(context, scope.havoc())) : called);
            },
        }),
    );
    return ControlFlow.join(flows);
});

// --- [COMMANDS]

const execute = (expr: CallExpr, stmt: Stmt): Step =>
    concretize(
        [expr, ...stmt.redirs],
        Effect.fnUntraced(function* (inside) {
            const expanded = yield* inside.words(expr.args);
            const { words } = expanded;
            const assign = (start: AnalysisContext, next: (after: AnalysisContext, assignments: Invocation['assigns']) => ReturnType<Step>) =>
                Effect.flatMap(
                    Effect.reduce(
                        expr.assigns,
                        () => ({ context: start, assigns: Chunk.empty<Invocation['assigns'][number]>(), isFailed: false }),
                        (state, node) =>
                            state.isFailed
                                ? Effect.succeed(state)
                                : Effect.map(state.context.assign(node), ({ context, name, word, apply, isFailed }) => {
                                      const { scope } = context;
                                      const refused = (words.length === 0 || !scope.dialect.isBash) && Option.contains(scope.attributes(name).readonly, true);
                                      const after = scope.set(name, apply(scope.get(name)), words.length > 0 || undefined);
                                      return { context: context.with({ scope: after }), assigns: Chunk.append(state.assigns, { name, value: word }), isFailed: isFailed || refused };
                                  }),
                    ),
                    ({ context, assigns, isFailed }) => (isFailed ? abort(context) : next(context, Chunk.toReadonlyArray(assigns))),
                );
            const invoke: Parameters<typeof redirect>[2] = (context, parts) =>
                assign(context, (after, assigns) => {
                    const { scope } = after;
                    const command = { ...parts, assigns };
                    const name = Option.flatMap(Array.head(words), Struct.get('text'));
                    const kept = scope.dialect.options.posix && Option.exists(name, (called) => special.has(called) && scope.functions(called).every(Option.isNone));
                    const execution = Option.match(name, { onNone: () => spawn(after, after.invoke(command, unknownProgram)), onSome: (text) => call(text, command, after) });
                    return kept || assigns.length === 0 ? execution : Effect.map(execution, (flow) => flow.map((end) => end.with({ scope: end.scope.restore(assigns.map(Struct.get('name')), context.scope) })));
                });
            const proceed = () => (words.length === 0 ? assign(expanded.context, (after) => redirect(stmt, after, (end) => Effect.succeed(ControlFlow.fromStatus(end.with({ scope: end.scope.withStatus(end.lastSubstitution) }))))) : redirect(stmt, expanded.context, invoke, words));
            return yield* expanded.isFailed ? abort(expanded.context) : proceed();
        }),
        ['PWD', 'OLDPWD'],
    );
const expandAliases =
    (expr: CallExpr, stmt: Stmt): Step =>
    (context) => {
        const { dialect, tree, source } = context.script;
        const aliasUses = expr.args.flatMap((word, index) =>
            Tree.literal(word).pipe(
                Option.filter((name) => !name.includes('\\') && !context.expandedAliases.has(name)),
                Option.flatMap((name) => Option.map(dialect.expandAlias(name, index === 0 && expr.assigns.length === 0), (replacement) => ({ name, replacement, start: tree.sourceIndex(word.start), end: tree.sourceIndex(word.end) }))),
                Option.toArray,
            ),
        );
        const parsed = Effect.suspend(() => {
            const start = stmt.redirs.reduce((from, redirection) => Math.min(from, tree.start(redirection)), tree.start(expr));
            const [rest, pieces] = Array.mapAccum(aliasUses, start, (from, item) => [item.end, `${source.slice(from, item.start)}${item.replacement}`]);
            return Effect.option(context.services.parse(`${pieces.join('')}${source.slice(rest, tree.bodyEnd(stmt))}`, dialect));
        });
        const expandedAliases = new Set([...context.expandedAliases, ...aliasUses.map(Struct.get('name'))]);
        return Effect.flatMap(aliasUses.length === 0 ? Effect.succeedNone : parsed, Option.match({ onNone: () => execute(expr, stmt)(context), onSome: (script) => run(script.tree.syntax.stmts)(context.with({ script, expandedAliases })) }));
    };
const declare = ({ variant, args }: Extract<Command, { readonly type: 'DeclClause' }>, stmt: Stmt): Step => {
    const name = variant?.value ?? '';
    return concretize(
        [...args, ...stmt.redirs],
        Effect.fnUntraced(function* (inside) {
            const declared = yield* Effect.reduce(
                args,
                () => ({ context: inside, words: Chunk.of(CommandWord.of(name)), assignments: Chunk.empty<readonly [CommandWord, Effect.Success<ReturnType<AnalysisContext['assign']>>]>(), isFailed: false }),
                (state, arg) => {
                    const named = () =>
                        Effect.map(state.context.assign(arg), (assignment) => {
                            const word = assignment.word.withPrefix(assignment.naked ? assignment.name : `${assignment.name}=`);
                            return { context: assignment.context, words: Chunk.append(state.words, word), assignments: Chunk.append(state.assignments, [word, assignment] as const), isFailed: assignment.isFailed };
                        });
                    const unnamed = () => Effect.map(state.context.words(Array.fromNullishOr(arg.value)), ({ context, words, isFailed }) => ({ ...state, context, words: Chunk.appendAll(state.words, Chunk.fromIterable(words)), isFailed }));
                    return state.isFailed ? Effect.succeed(state) : (arg.name === null ? unnamed : named)();
                },
            );
            const invoke: Parameters<typeof redirect>[2] = Effect.fnUntraced(function* (context, command) {
                const invocation = context.invoke(command, { _tag: 'Builtin', name }, yield* context.services.findUsage(name));
                return yield* spawn(context, invocation, new Map(declared.assignments));
            });
            return yield* declared.isFailed ? abort(declared.context) : redirect(stmt, declared.context, invoke, Chunk.toReadonlyArray(declared.words));
        }),
        ['PWD'],
    );
};
const choose = ({ word, items }: Extract<Command, { readonly type: 'CaseClause' }>): Step =>
    concretize(
        [word],
        Effect.fnUntraced(function* (context) {
            const subject = word === null ? undefined : yield* context.expand(word);
            const after = subject?.context ?? context;
            const candidate = subject?.expansion.text ?? Option.none();
            const visit =
                (index: number, prior?: CaseOperator): Step =>
                (current) =>
                    UndefinedOr.match(items[index], {
                        onUndefined: () => Effect.succeed(prior === undefined ? ControlFlow.succeed(current) : ControlFlow.fromStatus(current)),
                        onDefined: ({ op, stmts, patterns }) => {
                            const take = op === CaseOperator.Break ? run(stmts) : sequence([run(stmts), visit(index + 1, op)]);
                            const testPattern = (pattern: Word) => still(matches(pattern, (expanded) => (Option.contains(Tree.literal(pattern), '*') ? Option.some(true) : Option.flatMap(candidate, (value) => expanded.matches(value)))));
                            const tested = sequence(patterns.map(testPattern), ['nonzero']);
                            return prior === CaseOperator.Fallthrough ? take(current) : branch(tested, take, visit(index + 1, prior))(current);
                        },
                    });
            return yield* Option.isSome(subject?.expansion.failed ?? Option.none()) ? abort(after) : visit(0)(after);
        }),
    );
const iterate = (clause: Extract<Command, { readonly type: 'ForClause' }>): Step => {
    const { loop: iteration, select } = clause;
    const each = ({ name, names, inPos, items }: Extract<typeof iteration, { readonly type: 'WordIter' }>) => {
        const variables = Array.dedupe([...Array.fromNullishOr(name), ...names].map(({ value }) => value));
        return concretize(
            items,
            Effect.fnUntraced(function* (inside) {
                const { scope: from } = inside;
                const { words, context, isFailed } = yield* inside.words(items);
                const isListed = items.length > 0 || inPos.line > 0;
                const origins = isListed ? words.flatMap(({ field }) => Array.fromIterable(field.origins)) : from.get('@').origins;
                const listed = isListed ? CommandWord.positional(words) : from.positional;
                const groups = select ? Option.none() : Option.map(listed, Array.chunksOf(Math.max(variables.length, 1)));
                const bind = (scope: Scope, round: Option.Option<number>) => {
                    const group = Option.zipWith(groups, round, (all, index) => all[index] ?? []);
                    return variables.reduce((bound, variable, index) => bound.set(variable, Option.match(group, { onNone: () => Parameter.unknown(origins), onSome: (parameters) => parameters[index] ?? Parameter.of('') })), scope);
                };
                return yield* isFailed ? abort(context) : loop(clause, rounds(Option.map(groups, Array.length), bind))(context);
            }),
        );
    };
    const counted = ({ init, cond, post }: Extract<typeof iteration, { readonly type: 'CStyleLoop' }>) =>
        concretize([iteration], (context) =>
            Effect.flatMap(context.calculate(init), (start) =>
                loop(
                    clause,
                    () => still((head) => Effect.map(head.calculate(cond), (verdict) => ControlFlow.decide(cond === null ? Option.some(true) : verdict.expansion.truth, verdict.context))),
                    (next) => Effect.map(next.calculate(post), Struct.get('context')),
                )(start.context),
            ),
        );
    return Match.value(iteration).pipe(
        Match.withReturnType<Step>(),
        Match.when({ type: 'WordIter' }, each),
        Match.when({ type: 'CStyleLoop' }, counted),
        Match.orElse(() => loop(clause, rounds(Option.none()))),
    );
};
const dispatch: (command: Command, stmt: Stmt) => Step = Match.fn((...[command]: Parameters<typeof dispatch>) => command).pipe(
    Match.withReturnType<Step>(),
    Match.discriminatorsExhaustive('type')({
        CallExpr: (expr, _, stmt) => expandAliases(expr, stmt),
        DeclClause: (clause, _, stmt) => declare(clause, stmt),
        Block: ({ stmts }) => run(stmts),
        Subshell: ({ stmts }) => subshell(run(stmts)),
        BinaryCmd: (binary) => (pipes.has(binary.op) ? pipe(binary) : chain(binary.op, run([binary.x]), run([binary.y]))),
        IfClause: (clause, _, stmt) => {
            const then = run(clause.then);
            const otherwise = clause.else === null ? pass : dispatch(clause.else, stmt);
            return clause.cond.length === 0 ? then : branch(run(clause.cond), then, otherwise);
        },
        WhileClause: (clause) => {
            const tested = alter(run(clause.cond), (flow) => (clause.until ? flow.route({ zero: (met) => ControlFlow.of('nonzero', met), nonzero: (unmet) => ControlFlow.of('zero', unmet) }) : flow));
            return loop(clause, () => tested);
        },
        ForClause: iterate,
        RepeatClause: (clause) => concretize([clause.count], (context) => Effect.flatMap(context.calculate(clause.count), (count) => loop(clause, rounds(Option.map(count.expansion.text, Number.Number)))(count.context))),
        CaseClause: choose,
        FuncDecl:
            ({ name, names, body }, _, stmt) =>
            (context) => {
                const functionNames = [...Array.fromNullishOr(name), ...names].map(({ value }) => value);
                return Effect.succeed(ControlFlow.succeed(context, context.scope.define(functionNames, body ?? stmt, context.script)));
            },
        ArithmCmd: (clause) => decides(clause.x, clause),
        LetClause: ({ exprs }) => sequence(exprs.map((expression) => decides(expression, expression))),
        TestClause: ({ x }) => test(x),
        TimeClause: (clause) => run([clause.stmt]),
        TestDecl: ({ body }) => subshell(run([body])),
        CoprocClause: ({ stmt }) =>
            alter(
                run([stmt]),
                (_, context) => ControlFlow.succeed(context),
                (context) => context.detach().set({ background: true }),
            ),
        TryClause:
            ({ try: tried, always }) =>
            (context) =>
                Effect.flatMap(run(tried?.stmts ?? [])(context), (flow) => {
                    const ended = flow.reach();
                    return always === null || Option.isNone(ended) ? Effect.succeed(flow) : Effect.map(run(always.stmts)(context.with(ended.value.state)), (after) => ControlFlow.join([flow.without('zero', 'nonzero'), after]));
                }),
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { analyze };
