import { Array, Effect, Function, Match, Number, Option, Predicate, Record, String, Struct, UndefinedOr } from 'effect';
import { BinCmdOperator, BinTestOperator, type BinaryCmd, type CallExpr, CaseOperator, type CmdSubst, type Command, type Node, type ProcSubst, type Stmt, type TestExpr, UnTestOperator, type Word } from 'sh-syntax';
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

type Step<Args extends readonly unknown[] = []> = (scope: Scope, context: AnalysisContext, ...args: Args) => Effect.Effect<ControlFlow, ShellError>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const analyze = Effect.fnUntraced(function* (script: Script, services: AnalysisContext['services']) {
    const [flow, invocations] = yield* (yield* AnalysisContext.start(script, services)).capture((context) => run(script.tree.syntax.stmts)(script.scope, context));
    return { invocations: flatten(invocations), after: flow.reach('zero', 'nonzero', 'returns') };
});

// --- [STEPS]

const abort = (scope: Scope) => Effect.succeed(ControlFlow.of('exits', scope.withStatus(Scope.failed)));
const pass: Step = (scope) => Effect.succeed(ControlFlow.succeed(scope));
const sequence =
    (steps: readonly Step[], ends: Array.NonEmptyReadonlyArray<'zero' | 'nonzero'> = ['zero', 'nonzero']): Step =>
    (scope, context) =>
        Effect.reduce(
            steps,
            () => ControlFlow.of(ends[0], scope),
            (flow, step) => flow.follow((next) => step(next, context), ...ends),
        );
const branch =
    (condition: Step, zero: Step, nonzero: Step): Step =>
    (scope, context) =>
        Effect.flatMap(condition(scope, context.with({ isErrexitIgnored: true })), (flow) =>
            flow.branch(
                (next) => zero(next, context),
                (next) => nonzero(next, context),
            ),
        );
const alter =
    (step: Step, change: (flow: ControlFlow, scope: Scope) => ControlFlow, adapt: (context: AnalysisContext, scope: Scope) => AnalysisContext = Function.identity): Step =>
    (scope, context) =>
        Effect.map(step(scope, adapt(context, scope)), (flow) => change(flow, scope));
const negate = (step: Step): Step =>
    alter(
        step,
        (flow) => flow.negate(),
        (context) => context.with({ isErrexitIgnored: true }),
    );
const chain =
    (op: BinCmdOperator | BinTestOperator, left: Step, right: Step): Step =>
    (scope, context) =>
        Effect.flatMap(left(scope, context.with({ isErrexitIgnored: true })), (flow) => flow.follow((next) => right(next, context), op === BinCmdOperator.AndStmt ? 'zero' : 'nonzero'));
const subshell = (step: Step): Step =>
    alter(
        step,
        (flow, outer) => flow.contain(outer),
        (context, { dialect }) => context.detach(dialect).enter({ _tag: 'Subshell' }),
    );
const run = (stmts: readonly (Stmt | null)[]): Step => (stmts.length === 0 ? pass : sequence(stmts.flatMap(Array.fromNullishOr).map(perform)));

// --- [WORDS]

const concretize =
    (nodes: readonly (Node | null)[], step: Step<[substitution: Option.Option<ControlFlow>]>, read: readonly string[] = []): Step =>
    (scope, context) => {
        const reads = nodes.flatMap(Array.fromNullishOr).map(context.script.tree.reads);
        const substitutions = reads.flatMap(Struct.get('substitutions'));
        const names = ['HOME', 'IFS', ...read, ...reads.flatMap(Struct.get('names'))];
        const expand = (single: Scope) => {
            const print = Effect.fnUntraced(function* (body: CmdSubst | ProcSubst) {
                const child = context.with({ isErrexitIgnored: single.dialect.isBash }).substitute(body);
                const [flow, invocations] = yield* child.capture((inside) => run(body.stmts)(single, inside));
                yield* context.emit(...invocations);
                const labels = flatten(invocations).flatMap(({ inner, label }) => (inner.length === 0 ? [label] : []));
                return { body, flow, labels: Array.dedupe(labels) };
            });
            return substitutions.length === 0
                ? step(single, context, Option.none())
                : Effect.flatMap(Effect.forEach(substitutions, print), (results) => {
                      const programs = new Map([...context.programs, ...results.map(({ body, labels }) => [body, labels] as const)]);
                      const last = Array.findLast(results, ({ body }) => body.type === 'CmdSubst');
                      return step(single, context.with({ programs }), Option.map(last, Struct.get('flow')));
                  });
        };
        return context.alternatives(scope, names).pipe(Effect.flatMap(Effect.forEach(expand)), Effect.map(ControlFlow.join));
    };
const decides = (node: Parameters<Script['calculate']>[0], clause: Node): Step =>
    concretize([clause], (scope, context) => {
        const verdict = context.calculate(node, scope);
        return Effect.succeed(ControlFlow.decide(verdict.truth, verdict.scope));
    });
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
const still = (step: Step): Step => alter(step, (flow, { status }) => flow.map((scope, end) => (end === 'zero' || end === 'nonzero' ? scope.withStatus(status) : scope)));
const matches = (word: Word, holds: (expansion: Expansion) => Option.Option<boolean>): Step =>
    concretize([word], (scope, context) => {
        const expanded = context.script.expand(word, { scope, programs: context.programs });
        return Option.isSome(expanded.failed) ? abort(expanded.scope) : Effect.succeed(ControlFlow.decide(holds(expanded), expanded.scope));
    });

// --- [LOOPS]

const loop =
    (clause: Extract<Command, { readonly do: readonly Stmt[] }>, condition: (round: Option.Option<number>) => Step, after: (scope: Scope, context: AnalysisContext) => Scope = Function.identity): Step =>
    (scope, context) => {
        const counts = clause.type === 'RepeatClause' || (clause.type === 'ForClause' && clause.loop?.type === 'WordIter');
        const inside = context.loop(clause, false);
        const testing = context.loop(clause, true);
        const breaks = { _tag: 'breaks', level: inside.loops } as const;
        const continues = { _tag: 'continues', level: inside.loops } as const;
        const continuesTest = !(clause.type === 'WhileClause' && clause.until && (scope.dialect.isBash || scope.dialect.isZsh));
        const body = run(clause.do);
        const thresholds = Function.memoize((initial: Scope) => new Set([...initial.texts, ...context.script.texts(clause)]));
        const runRound = Effect.fnUntraced(function* (head: Scope, round: Option.Option<number>, last: Option.Option<Scope>, left: ControlFlow): Effect.fn.Return<ControlFlow, ShellError> {
            const tested = yield* condition(round)(head, testing);
            const entered = tested.reach('zero');
            const stopped = continuesTest ? tested.reach('nonzero', breaks) : tested.reach('nonzero', breaks, continues);
            const isKnown = Option.exists(round, (index) => index < context.services.maxLoopedCommands) && Option.isSome(entered) && Option.isNone(stopped) && !(yield* inside.isSpent);
            const stop = (ended: Scope) => (Option.contains(round, 0) ? ControlFlow.succeed(ended) : ControlFlow.fromStatus(ended.withStatus(head.status)));
            const isCovered = !(counts && Option.isSome(round)) && Option.exists(Option.all([last, entered]), ([before, met]) => before.covers(met));
            const bodyFlow = isCovered || Option.isNone(entered) ? ControlFlow.none : yield* body(entered.value, inside);
            const exits = ControlFlow.join([left, tested.without('zero', 'nonzero', breaks, continues), Option.match(stopped, { onNone: () => ControlFlow.none, onSome: stop }), bodyFlow.without('zero', 'nonzero', continues).settleStatus(breaks)]);
            const repeats = continuesTest ? ControlFlow.join([bodyFlow, tested.without('zero', 'nonzero')]) : bodyFlow;
            const again = repeats.reach('zero', 'nonzero', continues);
            const resume = (next: Scope) => {
                const ready = after(next, inside);
                const nextHead = isKnown ? ready : head.widen(ready, thresholds(scope));
                return nextHead === head && Option.isNone(round) && Option.isNone(entered) ? Effect.succeed(exits) : runRound(nextHead, isKnown ? Option.map(round, Number.increment) : Option.none(), entered, exits);
            };
            return isCovered ? exits : yield* Option.match(again, { onNone: () => Effect.succeed(exits), onSome: resume });
        });
        return runRound(scope, Option.some(0), Option.none(), ControlFlow.none);
    };
const rounds =
    (count: Option.Option<number>, bind: (scope: Scope, round: Option.Option<number>) => Scope = Function.identity) =>
    (round: Option.Option<number>): Step =>
    (scope) => {
        const isLeft = Option.zipWith(round, count, (index, total) => index < total);
        const status = Option.isNone(isLeft) ? Parameter.unknown() : scope.status;
        return Effect.succeed(ControlFlow.decide(isLeft, scope).route({ zero: (met) => ControlFlow.of('zero', bind(met.withStatus(status), round)) }));
    };

// --- [STATEMENTS]

const enforce =
    (step: Step): Step =>
    (scope, context) =>
        Effect.map(step(scope, context), (flow) => (context.isErrexitIgnored ? flow : flow.route({ nonzero: (failed) => ControlFlow.of(failed.isEnabled('errexit') ? 'exits' : 'nonzero', failed) })));
const perform = (stmt: Stmt): Step => {
    const { cmd, redirs, negated } = stmt;
    const step = cmd === null ? pass : dispatch(cmd, stmt);
    const redirected = concretize(redirs, (scope, context) => redirect(stmt, scope, context, step), ['PWD']);
    const opened: Step = (scope, context) => (cmd?.type === 'CallExpr' || cmd?.type === 'DeclClause' || (redirs.length === 0 && !context.pipeStderr) ? step(scope, context) : redirected(scope, context));
    const settles = errexitCommands.has(cmd?.type) || (cmd?.type === 'BinaryCmd' && pipes.has(cmd.op));
    const checked = settles && !negated ? enforce(opened) : opened;
    const job = negated ? negate(opened) : checked;
    return Tree.isAsynchronous(stmt)
        ? alter(
              job,
              (_, scope) => ControlFlow.succeed(scope),
              (context, { dialect }) => context.detach(dialect).set({ background: true, stdin: { _tag: 'Closed' } }),
          )
        : job;
};
const redirect = Effect.fnUntraced(function* (stmt: Stmt, scope: Scope, context: AnalysisContext, invoke: Step<[command: Parameters<AnalysisContext['invoke']>[0]]>, words: Invocation['words'] = []) {
    const opened = yield* context.redirect(stmt.redirs, scope);
    const { redirections, isFailed } = opened;
    yield* (isFailed || words.length === 0) && redirections.length > 0 ? opened.context.emit(opened.context.invoke({ stmt, words: [], redirections }, opened.scope, { _tag: 'Shell' })) : Effect.void;
    return isFailed ? ControlFlow.decide(Option.some(false), opened.scope) : yield* invoke(opened.scope, opened.context, { stmt, words, redirections });
});
const pipe = (binary: BinaryCmd): Step => {
    const stages = (stmt: Stmt | null, outgoing?: BinCmdOperator): readonly { readonly step: Step; readonly outgoing: BinCmdOperator | undefined }[] =>
        Array.fromNullishOr(stmt).flatMap((node) => (node.cmd?.type === 'BinaryCmd' && pipes.has(node.cmd.op) && !node.negated ? [...stages(node.cmd.x, node.cmd.op), ...stages(node.cmd.y, outgoing)] : [{ step: perform(node), outgoing }]));
    const commands = [...stages(binary.x, binary.op), ...stages(binary.y)];
    const count = commands.length;
    return (scope, context) => {
        const pipeline = context.script.tree.start(binary);
        const executePipeline = (from: Scope) => {
            const { lastpipe, pipefail } = from.dialect.options;
            return Effect.reduce(
                commands,
                () => ControlFlow.succeed(from),
                (prior, { step, outgoing }, index) => {
                    const isLast = index + 1 === count;
                    const current = isLast && lastpipe;
                    const stage = (current ? context : context.detach(from.dialect)).pipeline({ pipeline, index, count }, outgoing);
                    return Effect.map(step(from, isLast ? stage : stage.with({ isErrexitIgnored: true })), (flow) => {
                        const ended = current ? flow : flow.contain(from);
                        return pipefail ? ended.route({ zero: (after) => prior.map(({ status }) => after.withStatus(status)) }) : ended;
                    });
                },
            );
        };
        return Effect.map(Effect.forEach(scope.split([]), executePipeline), ControlFlow.join);
    };
};

// --- [NESTING]

const flatten = (invocations: readonly Invocation[]): readonly Invocation[] => invocations.flatMap((invocation) => [invocation, ...flatten(invocation.inner)]);
const nest = Effect.fnUntraced(function* (invocation: Invocation, scope: Scope, context: AnalysisContext): Effect.fn.Return<Invocation, ShellError> {
    const { stdin, words } = invocation;
    const name = Option.getOrElse(invocation.name, () => '');
    const isMoved = invocation.arguments.collect('directory').length > 0;
    const cleared = Option.match(invocation.arguments.cleared, { onNone: () => scope, onSome: (value) => scope.clear(value) });
    const entered = isMoved || Option.isSome(invocation.arguments.host) ? cleared.set('PWD', isMoved ? Parameter.from(invocation.arguments.folder.text) : Parameter.unknown()) : cleared;
    const environment = invocation.arguments.environment.reduce((from, [key, value]) => from.set(key, value, true), entered);
    const remote = Option.orElse(Option.map(invocation.arguments.host, Struct.get('field')), () => context.remote);
    const inside = context.with({ remote }).enter({ _tag: 'Wrapper', name }).set({ stage: Option.none(), background: false });
    const isFed = Option.exists(invocation.arguments.input, ({ roles }) => roles.includes('command'));
    const wrapped = isFed ? inside.set({ stdin: { _tag: 'Closed' } }) : inside;
    const commands = yield* Effect.forEach(invocation.arguments.commands, (command) => {
        const parts = { stmt: invocation.stmt, words: command, redirections: invocation.redirections };
        return Option.match(Option.flatMap(Array.head(command), Struct.get('program')), {
            onNone: () => Effect.succeed(wrapped.invoke(parts, entered, unknownProgram)),
            onSome: (program) => Effect.flatMap(context.services.findUsage(program), (usage) => nest(wrapped.invoke(parts, entered, { _tag: 'External', name: program }, usage), environment, wrapped)),
        });
    });
    const shell = Option.getOrElse(Option.flatMap(Array.head(words), Struct.get('text')), () => name);
    const bodies = yield* Effect.forEach(
        invocation.arguments.sources,
        Effect.fnUntraced(function* ({ from, isShell, commandName, operands }) {
            const dialect = Option.isSome(remote) ? Option.some(remoteShell) : yield* context.services.probe(isShell ? shell : 'sh', context.script.dialect.environment);
            const read = Match.valueTags(from, { Text: ({ text }) => ({ source: Effect.succeed(text), frames: [], stdin }), File: ({ path }) => ({ source: inside.fetch(path), frames: framesOf(path), stdin }), Input: () => ({ source: inside.readAll(), frames: [], stdin: { _tag: 'Closed' as const } }) });
            const opened = yield* inside.open(yield* read.source, dialect);
            return yield* Effect.transposeOption(
                Option.map(opened, (body) => {
                    const { scope: started, tree } = body.script;
                    const switched = isShell ? started.configure(Dialect.switches(words.slice(1).map((word) => Option.getOrElse(word.text, () => ''))).flat()) : started;
                    const called = Option.getOrElse(Option.flatMap(commandName, Struct.get('text')), () => started.name);
                    const innerScope = environment.enter(switched, CommandWord.positional(operands), called);
                    const innerContext = body
                        .with({ expandedAliases: new Set(), isErrexitIgnored: false, loops: 0, isReturnAllowed: false })
                        .enter(...read.frames)
                        .set({ stdin: read.stdin });
                    return Effect.map(
                        innerContext.capture((deeper) => run(tree.syntax.stmts)(innerScope, deeper)),
                        ([, invocations]) => invocations,
                    );
                }),
            );
        }),
    );
    return new Invocation({ ...invocation, inner: [...commands, ...Array.getSomes(bodies).flat()], opaque: invocation.opaque || bodies.some(Option.isNone) });
});
const framesOf = ({ text }: Field): Invocation['contexts'] => Option.toArray(text).map((path) => ({ _tag: 'File', path }));

// --- [CALLS]

const spawn: Step<[Invocation]> = Effect.fnUntraced(function* (scope, context, invocation) {
    const { program } = invocation;
    const { printed, flow } = program._tag === 'Builtin' ? yield* runBuiltin(program.name, invocation, scope, context) : { printed: Option.none<string>(), flow: ControlFlow.unknownStatus(scope) };
    const nested = yield* nest(invocation, scope, context);
    const stdout = !nested.opaque && nested.arguments.sources.length > 0 ? Option.orElse(printed, () => Option.some('')) : printed;
    yield* Effect.andThen(context.record(invocation, stdout), context.emit(nested));
    return flow;
});
const chdir: Step<[Invocation]> = Effect.fnUntraced(function* (scope, context, invocation) {
    const directories = Option.filter(invocation.args, (args) => args.length <= 1 && !args.some(String.startsWith('-')));
    const target = Option.flatMap(directories, ([directory]) => Option.orElse(Option.fromUndefinedOr(directory), () => scope.get('HOME').text));
    const base = Option.exists(target, String.startsWith('/')) ? Option.some('/') : scope.get('PWD').text;
    const folder = Option.flatMap(Option.all([target, base]), ([directory, from]) => Field.known(directory).resolve(Field.known(from)).text);
    const isEntered = Option.isSome(folder) && Option.isNone(context.remote) && (yield* context.services.directory(folder.value));
    yield* context.emit(invocation);
    const entered = ControlFlow.succeed(scope.set('OLDPWD', scope.get('PWD')).set('PWD', Parameter.from(folder)));
    return isEntered ? entered : ControlFlow.join([entered, ControlFlow.fail(scope)]);
});
const include: Step<[Invocation]> = Effect.fnUntraced(function* (scope, context, invocation) {
    const [file] = invocation.arguments.files;
    const opened = file === undefined ? Option.none() : yield* context.open(yield* context.fetch(file.path), Option.some(context.script.dialect));
    yield* context.emit(new Invocation({ ...invocation, opaque: Option.isNone(opened) }));
    const operands = file?.operands ?? [];
    const passed = scope.dialect.isPosix ? Option.none() : CommandWord.positional(operands);
    const enter = (body: AnalysisContext) => run(body.script.tree.syntax.stmts)(operands.length === 0 ? scope : scope.withPositional(passed), body.with({ loops: scope.dialect.isZsh ? 0 : context.loops, isReturnAllowed: true }).enter(...(file === undefined ? [] : framesOf(file.path))));
    const flow = yield* Option.match(opened, { onNone: () => Effect.succeed(ControlFlow.unknownStatus(scope.havoc())), onSome: enter });
    return flow.settleStatus('returns').map((after) => (operands.length === 0 || Option.isNone(opened) ? after : after.withPositional(scope.positional)));
});
const evaluate = (enter: (scope: Scope) => Scope, leave: (flow: ControlFlow, scope: Scope) => ControlFlow): Step<[Invocation]> =>
    Effect.fnUntraced(function* (scope, context, invocation) {
        const source = Array.match(invocation.arguments.sources, { onEmpty: () => Option.some(''), onNonEmpty: ([{ from }]) => (from._tag === 'Text' ? from.text : Option.none()) });
        const opened = yield* context.open(source, Option.some(context.script.dialect));
        const unread = context.invoke({ ...invocation, words: [], assigns: [] }, scope, { _tag: 'Unknown', origin: Origin.Script() });
        yield* context.emit(invocation, ...(Option.isNone(opened) ? [unread] : []));
        const flow = yield* Option.match(opened, { onNone: () => Effect.succeed(ControlFlow.unknownStatus(scope.havoc())), onSome: (body) => run(body.script.tree.syntax.stmts)(enter(scope), body.enter({ _tag: 'Eval' })) });
        return leave(flow, scope);
    });
const runNamedBuiltin: Step<[Invocation]> = Effect.fnUntraced(function* (scope, context, invocation) {
    const [words = []] = invocation.arguments.commands;
    const name = Option.getOrElse(Option.flatMap(Array.head(words), Struct.get('text')), () => '');
    const captured = context.capture((inside) => Effect.flatMap(context.services.findUsage(name), (usage) => callBuiltin(name)(scope, inside, inside.invoke({ ...invocation, words }, scope, { _tag: 'Builtin', name }, usage))));
    return yield* context.script.dialect.builtins.has(name) ? Effect.flatMap(captured, ([flow, inner]) => Effect.as(context.emit(new Invocation({ ...invocation, inner })), flow)) : spawn(scope, context, invocation);
});
const calls: Record.ReadonlyRecord<string, Step<[Invocation]>> = {
    cd: chdir,
    chdir,
    pushd: (scope, context, invocation) => (Option.exists(invocation.args, Predicate.isTupleOf(1)) ? chdir : spawn)(scope, context, invocation),
    builtin: runNamedBuiltin,
    command: runNamedBuiltin,
    source: include,
    '.': include,
    eval: evaluate(Function.identity, Function.identity),
    trap: evaluate(
        (scope) => scope.havoc(),
        (_, scope) => ControlFlow.succeed(scope),
    ),
};
const callBuiltin = (name: string): Step<[Invocation]> => Option.getOrElse(Record.get(calls, name), () => spawn);
const call = Effect.fnUntraced(function* (name: string, command: Parameters<AnalysisContext['invoke']>[0], scope: Scope, context: AnalysisContext): Effect.fn.Return<ControlFlow, ShellError> {
    const { dialect } = scope;
    const isBuiltin = context.script.dialect.builtins.has(name);
    const short = isBuiltin ? name : Option.getOrElse(Option.flatMap(Array.head(command.words), Struct.get('program')), () => name);
    const usage = yield* context.services.findUsage(short);
    const program: Invocation['program'] = isBuiltin ? { _tag: 'Builtin', name } : { _tag: 'External', name: short };
    const lent = dialect.isZsh ? [] : (command.assigns ?? []).map((assigned) => assigned.name);
    const flows = yield* Effect.forEach(
        scope.functions(name),
        Option.match({
            onNone: () => (isBuiltin ? callBuiltin(name) : spawn)(scope, context, context.invoke(command, scope, program, usage)),
            onSome: ({ body, script }) => {
                const isRecursive = context.calls.has(body);
                const inside = context.with({ script, calls: new Set([...context.calls, body]), loops: dialect.isZsh ? context.loops : 0, isReturnAllowed: true }).enter({ _tag: 'Function', name });
                const called = Effect.map(perform(body)(scope.call(CommandWord.positional(command.words.slice(1)), lent), inside), (flow) => flow.settleStatus('returns').map((after) => after.return(scope)));
                const kind: Invocation['program'] = isRecursive ? { _tag: 'Unknown', origin: Origin.Recursion() } : { _tag: 'Function', name };
                return Effect.andThen(context.emit(context.invoke(command, scope, kind)), isRecursive ? Effect.succeed(ControlFlow.unknownStatus(scope.havoc())) : called);
            },
        }),
    );
    return ControlFlow.join(flows);
});

// --- [COMMANDS]

const execute = (expr: CallExpr, stmt: Stmt): Step =>
    concretize(
        [expr, ...stmt.redirs],
        (from, inside, substitution) => {
            const expanded = inside.words(expr.args, from);
            const { words } = expanded;
            const assign = (start: Scope, next: (after: Scope, assignments: Invocation['assigns']) => ReturnType<Step>) => {
                const [after, assigned] = Array.mapAccum(expr.assigns, start, (scope, node) => {
                    const entry = inside.assign(node, scope);
                    const { name } = entry;
                    const value = entry.apply(entry.scope.get(name));
                    return [entry.scope.set(name, value, words.length > 0 || undefined), entry];
                });
                const refused = (words.length === 0 || !start.dialect.isBash) && assigned.some(({ name }) => Option.contains(start.attributes(name).readonly, true));
                return refused || assigned.some(Struct.get('isFailed'))
                    ? abort(after)
                    : next(
                          after,
                          assigned.map(({ name, word }) => ({ name, value: word })),
                      );
            };
            const finish: Step = (end) => Effect.succeed(Option.match(substitution, { onNone: () => ControlFlow.succeed(end), onSome: (flow) => flow.contain(end) }));
            const invoke: Parameters<typeof redirect>[3] = (scope, context, parts) =>
                assign(scope, (after, assigns) => {
                    const command = { ...parts, assigns };
                    const name = Option.flatMap(Array.head(words), Struct.get('text'));
                    const kept = after.dialect.options.posix && Option.exists(name, (called) => special.has(called) && after.functions(called).every(Option.isNone));
                    const execution = Option.match(name, {
                        onNone: () => {
                            const invocation = context.invoke(command, after, unknownProgram);
                            return Effect.as(Effect.andThen(context.emit(invocation), context.record(invocation)), ControlFlow.unknownStatus(after.havoc()));
                        },
                        onSome: (text) => call(text, command, after, context),
                    });
                    return kept || assigns.length === 0 ? execution : Effect.map(execution, (flow) => flow.map((end) => end.restore(assigns.map(Struct.get('name')), scope)));
                });
            const proceed = () => (words.length === 0 ? assign(expanded.scope, (after) => redirect(stmt, after, inside, finish)) : redirect(stmt, expanded.scope, inside, invoke, words));
            return expanded.isFailed ? abort(expanded.scope) : proceed();
        },
        ['PWD', 'OLDPWD'],
    );
const expandAliases =
    (expr: CallExpr, stmt: Stmt): Step =>
    (scope, context) => {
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
        return Effect.flatMap(aliasUses.length === 0 ? Effect.succeedNone : parsed, Option.match({ onNone: () => execute(expr, stmt)(scope, context), onSome: (script) => run(script.tree.syntax.stmts)(scope, context.with({ script, expandedAliases })) }));
    };
const declare = ({ variant, args }: Extract<Command, { readonly type: 'DeclClause' }>, stmt: Stmt): Step => {
    const name = variant?.value ?? '';
    return concretize(
        [...args, ...stmt.redirs],
        (from, inside) => {
            const [after, declared] = Array.mapAccum(args, from, (scope, arg) => {
                const named = () => {
                    const assignment = inside.assign(arg, scope);
                    const word = assignment.word.withPrefix(assignment.naked ? assignment.name : `${assignment.name}=`);
                    return { scope: assignment.scope, words: [word], assignments: [[word, assignment] as const], isFailed: assignment.isFailed };
                };
                const entry = arg.name === null ? { ...inside.words(Array.fromNullishOr(arg.value), scope), assignments: [] } : named();
                return [entry.scope, entry];
            });
            const invoke: Parameters<typeof redirect>[3] = Effect.fnUntraced(function* (scope, context, command) {
                const invocation = context.invoke(command, scope, { _tag: 'Builtin', name }, yield* context.services.findUsage(name));
                const { printed, flow } = yield* runBuiltin(name, invocation, scope, context, new Map(declared.flatMap(Struct.get('assignments'))));
                yield* Effect.andThen(context.emit(invocation), context.record(invocation, printed));
                return flow;
            });
            return declared.some(Struct.get('isFailed')) ? abort(after) : redirect(stmt, after, inside, invoke, [CommandWord.of(name), ...declared.flatMap(Struct.get('words'))]);
        },
        ['PWD'],
    );
};
const choose = ({ word, items }: Extract<Command, { readonly type: 'CaseClause' }>): Step =>
    concretize([word], (scope, context) => {
        const [after, [subject]] = context.expand(Array.fromNullishOr(word), scope);
        const candidate = subject?.text ?? Option.none();
        const visit =
            (index: number, prior?: CaseOperator): Step =>
            (current, inside) =>
                UndefinedOr.match(items[index], {
                    onUndefined: () => Effect.succeed(prior === undefined ? ControlFlow.succeed(current) : ControlFlow.fromStatus(current)),
                    onDefined: ({ op, stmts, patterns }) => {
                        const take = op === CaseOperator.Break ? run(stmts) : sequence([run(stmts), visit(index + 1, op)]);
                        const testPattern = (pattern: Word) => still(matches(pattern, (expanded) => (Option.contains(Tree.literal(pattern), '*') ? Option.some(true) : Option.flatMap(candidate, (value) => expanded.matches(value)))));
                        const tested = sequence(patterns.map(testPattern), ['nonzero']);
                        return prior === CaseOperator.Fallthrough ? take(current, inside) : branch(tested, take, visit(index + 1, prior))(current, inside);
                    },
                });
        return Option.isSome(subject?.failed ?? Option.none()) ? abort(after) : visit(0)(after, context);
    });
const iterate = (clause: Extract<Command, { readonly type: 'ForClause' }>): Step => {
    const { loop: iteration, select } = clause;
    const each = ({ name, names, inPos, items }: Extract<typeof iteration, { readonly type: 'WordIter' }>) => {
        const variables = Array.dedupe([...Array.fromNullishOr(name), ...names].map(({ value }) => value));
        return concretize(items, (from, inside) => {
            const { words, scope: expanded, isFailed } = inside.words(items, from);
            const isListed = items.length > 0 || inPos.line > 0;
            const origins = isListed ? words.flatMap(({ field }) => Array.fromIterable(field.origins)) : from.get('@').origins;
            const listed = isListed ? CommandWord.positional(words) : from.positional;
            const groups = select ? Option.none() : Option.map(listed, Array.chunksOf(Math.max(variables.length, 1)));
            const bind = (scope: Scope, round: Option.Option<number>) => {
                const group = Option.zipWith(groups, round, (all, index) => all[index] ?? []);
                return variables.reduce((bound, variable, index) => bound.set(variable, Option.match(group, { onNone: () => Parameter.unknown(origins), onSome: (parameters) => parameters[index] ?? Parameter.of('') })), scope);
            };
            return isFailed ? abort(expanded) : loop(clause, rounds(Option.map(groups, Array.length), bind))(expanded, inside);
        });
    };
    const counted = ({ init, cond, post }: Extract<typeof iteration, { readonly type: 'CStyleLoop' }>) =>
        concretize([iteration], (scope, context) =>
            loop(
                clause,
                () =>
                    still((head, inside) => {
                        const verdict = inside.calculate(cond, head);
                        return Effect.succeed(ControlFlow.decide(cond === null ? Option.some(true) : verdict.truth, verdict.scope));
                    }),
                (next, inside) => inside.calculate(post, next).scope,
            )(context.calculate(init, scope).scope, context),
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
        RepeatClause: (clause) =>
            concretize([clause.count], (scope, context) => {
                const count = context.calculate(clause.count, scope);
                return loop(clause, rounds(Option.map(count.text, Number.Number)))(count.scope, context);
            }),
        CaseClause: choose,
        FuncDecl:
            ({ name, names, body }, _, stmt) =>
            (scope, context) => {
                const functionNames = [...Array.fromNullishOr(name), ...names].map(({ value }) => value);
                return Effect.succeed(ControlFlow.succeed(scope.define(functionNames, body ?? stmt, context.script)));
            },
        ArithmCmd: (clause) => decides(clause.x, clause),
        LetClause: ({ exprs }) => sequence(exprs.map((expression) => decides(expression, expression))),
        TestClause: ({ x }) => test(x),
        TimeClause: (clause) => run([clause.stmt]),
        TestDecl: ({ body }) => subshell(run([body])),
        CoprocClause: ({ stmt }) =>
            alter(
                run([stmt]),
                (_, scope) => ControlFlow.succeed(scope),
                (context, { dialect }) => context.detach(dialect).set({ background: true }),
            ),
        TryClause:
            ({ try: tried, always }) =>
            (scope, context) =>
                Effect.flatMap(run(tried?.stmts ?? [])(scope, context), (flow) => {
                    const ended = flow.reach();
                    return always === null || Option.isNone(ended) ? Effect.succeed(flow) : Effect.map(run(always.stmts)(ended.value, context), (after) => ControlFlow.join([flow.without('zero', 'nonzero'), after]));
                }),
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { analyze };
