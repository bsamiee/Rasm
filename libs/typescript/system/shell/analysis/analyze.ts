import { Array, Effect, Function, Match, Number, Option, Predicate, Record, String, Struct } from 'effect';
import { BinCmdOperator, BinTestOperator, type CallExpr, type CaseItem, CaseOperator, type CmdSubst, type Command, type Node, type ProcSubst, type Stmt, type TestExpr, UnTestOperator, type Word } from 'sh-syntax';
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
const unrun = Parameter.of('0');
const remoteShell = Dialect.of('sh');
const unknownProgram = Invocation.Program.Unknown({ origin: Origin.Command({ name: Option.none() }) });

// --- [TYPES] ---------------------------------------------------------------------------

type Step = (scope: Scope, context: AnalysisContext) => Effect.Effect<ControlFlow, ShellError>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STEPS]

const pass: Step = (scope) => Effect.succeed(ControlFlow.succeed(scope));
const keep: Step = (scope) => Effect.succeed(ControlFlow.of('returns', scope).settleStatus('returns'));
const sequence =
    (steps: readonly Step[]): Step =>
    (scope, context) =>
        Effect.reduce(
            steps,
            () => ControlFlow.of('zero', scope),
            (flow, step) => flow.follow((next) => step(next, context), 'zero', 'nonzero'),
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
const guard = (step: Step, change: (flow: ControlFlow) => ControlFlow): Step => alter(step, change, (context) => context.with({ isErrexitIgnored: true }));
const negate = (step: Step): Step => guard(step, (flow) => flow.negate());
const chain =
    (op: BinCmdOperator | BinTestOperator, left: Step, right: Step): Step =>
    (scope, context) =>
        Effect.flatMap(left(scope, context.with({ isErrexitIgnored: true })), (flow) => flow.follow((next) => right(next, context), op === BinCmdOperator.AndStmt ? 'zero' : 'nonzero'));
const subshell = (step: Step): Step =>
    alter(
        step,
        (flow, outer) => flow.contain(outer),
        (context, { dialect }) => context.detach(dialect).enter(Invocation.EvaluationContext.Subshell()),
    );
const run = (stmts: readonly (Stmt | null)[]): Step => (stmts.length === 0 ? pass : sequence(stmts.flatMap(Array.fromNullishOr).map(perform)));

// --- [WORDS]

const print = (body: CmdSubst | ProcSubst, scope: Scope, context: AnalysisContext) =>
    context
        .with({ isErrexitIgnored: scope.dialect.isBash })
        .enter(Invocation.EvaluationContext.Substitution())
        .set({ stage: Option.none() })
        .capture((inside) => run(body.stmts)(scope, inside))
        .pipe(
            Effect.tap(([, invocations]) => context.emit(...invocations)),
            Effect.map(([, invocations]) => [body, Array.dedupe(flatten(invocations).flatMap(({ inner, label }) => (inner.length === 0 ? [label] : [])))] as const),
        );
const concretize =
    (nodes: readonly (Node | null)[], step: Step, read: readonly string[] = []): Step =>
    (scope, context) => {
        const reads = nodes.flatMap(Array.fromNullishOr).map(context.script.tree.reads);
        const substitutions = reads.flatMap(Struct.get('substitutions'));
        const names = ['HOME', 'IFS', ...read, ...reads.flatMap(Struct.get('names'))];
        const evaluated = (inside: AnalysisContext) =>
            Effect.flatMap(inside.alternatives(scope, names), (scopes) =>
                Effect.map(
                    Effect.forEach(scopes, (single) => step(single, inside)),
                    ControlFlow.join,
                ),
            );
        const printed = Effect.forEach(substitutions, (body) => print(body, scope, context));
        return substitutions.length === 0 ? evaluated(context) : Effect.flatMap(printed, (printers) => evaluated(context.with({ programs: new Map([...context.programs, ...printers]) })));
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
        Match.when({ type: 'Word' }, (word) => matches([word], (expansion) => Option.map(expansion.text, String.isNonEmpty))),
        Match.when(null, () => pass),
        Match.orElse((leaf) => decides(leaf, leaf)),
    );
const still = (step: Step): Step => alter(step, (flow, { status }) => flow.map((scope) => scope.withStatus(status)));
const matches = (words: readonly Word[], holds: (expansion: Expansion) => Option.Option<boolean>): Step =>
    concretize(words, (scope, context) => {
        const [after, expansions] = context.expand(words, scope);
        const verdicts = expansions.map(holds);
        return Effect.succeed(ControlFlow.decide(verdicts.some(Option.contains(true)) ? Option.some(true) : Option.map(Option.all(verdicts), () => false), after));
    });

// --- [LOOPS]

const loop =
    (clause: Extract<Command, { readonly do: readonly Stmt[] }>, condition: (round: Option.Option<number>) => Step, { counts = false, after = Function.identity }: { readonly counts?: boolean; readonly after?: (scope: Scope, context: AnalysisContext) => Scope } = {}): Step =>
    (scope, context) => {
        const inside = context.loop(clause, false);
        const breaks = `breaks ${inside.loops}` as const;
        const continues = `continues ${inside.loops}` as const;
        const thresholds = Function.memoize((entered: Scope) => new Set([...entered.texts, ...context.script.texts(clause)]));
        const runRound = (head: Scope, round: Option.Option<number>, last: { readonly entered: Option.Option<Scope>; readonly bodyFlow: ControlFlow }): Effect.Effect<ControlFlow, ShellError> =>
            Effect.gen(function* () {
                const tested = yield* condition(round)(head, context.loop(clause, true));
                const isKnown = Option.isSome(round) && !(tested.ends.has('zero') && tested.ends.has('nonzero')) && !(yield* inside.isSpent);
                const statuses = isKnown ? [round.value === 0 ? unrun : head.status] : [unrun, head.status];
                const done = tested.route({ zero: () => ControlFlow.none, nonzero: (unmet) => ControlFlow.join(statuses.map((status) => ControlFlow.of(breaks, unmet.withStatus(status)))) });
                const entered = tested.reach('zero');
                const isCovered = Option.exists(Option.all([last.entered, entered]), ([before, met]) => before.covers(met));
                const bodyFlow = isCovered || Option.isNone(entered) ? last.bodyFlow : yield* run(clause.do)(entered.value, inside);
                const left = ControlFlow.join([done, Option.isNone(entered) ? ControlFlow.none : bodyFlow.route(Struct.Record(['zero', 'nonzero', continues], () => ControlFlow.none))]);
                const again = Option.map(Option.isNone(entered) ? Option.none() : bodyFlow.reach('zero', 'nonzero', continues), (next) => after(next, inside));
                const isSettled = Option.isNone(again) || (isCovered && (!counts || Option.isNone(round)));
                const rest = isSettled ? ControlFlow.none : yield* isKnown ? runRound(again.value, Option.map(round, Number.increment), { entered, bodyFlow }) : runRound(head.widen(again.value, thresholds(scope)), Option.none(), { entered, bodyFlow });
                return isKnown || isSettled ? ControlFlow.join([left, rest]) : rest;
            });
        return Effect.map(runRound(scope, Option.some(0), { entered: Option.none(), bodyFlow: ControlFlow.none }), (flow) => flow.settleStatus(breaks));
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
    const runRedirected = concretize(
        redirs,
        Effect.fnUntraced(function* (scope, inside) {
            const redirections = inside.redirect(redirs, scope);
            const flow = yield* step(scope, inside.feed(redirections));
            yield* open(inside, redirections, stmt, scope);
            return flow;
        }),
        ['PWD'],
    );
    const opened = redirs.length === 0 || cmd?.type === 'CallExpr' || cmd?.type === 'DeclClause' ? step : runRedirected;
    const job = Tree.isAsynchronous(stmt)
        ? alter(
              opened,
              (_, scope) => ControlFlow.succeed(scope),
              (context, { dialect }) => context.detach(dialect).set({ background: true, stdin: Invocation.Stdin.Closed() }),
          )
        : opened;
    const isSettling = errexitCommands.has(cmd?.type) || (cmd?.type === 'BinaryCmd' && pipes.has(cmd.op));
    const errexitStep = isSettling ? enforce(job) : job;
    return negated ? negate(job) : errexitStep;
};
const open = (context: AnalysisContext, redirections: Invocation['redirections'], stmt: Stmt, scope: Scope): Effect.Effect<void> => {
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
                const stdin = index === 0 ? context.placement.stdin : Invocation.Stdin.Piped({ pipeline, index: index - 1 });
                const isCurrent = scope.dialect.options.lastpipe && index === steps.length - 1;
                const stageContext = isCurrent ? context : context.detach(scope.dialect);
                return perform(stage)(scope, stageContext.with({ isErrexitIgnored: context.isErrexitIgnored || errexitCommands.has(stage.cmd?.type) }).set({ stage: Option.some({ pipeline, index, count: steps.length }), stdin }));
            }),
            (flows) => {
                const last = flows.at(-1) ?? ControlFlow.unknownStatus(scope);
                const ended = scope.dialect.options.lastpipe ? last : last.contain(scope);
                const others = flows.slice(0, -1).map((flow) => flow.contain(scope));
                const isPassing = !scope.isEnabled('pipefail') || others.every(({ ends }) => ends.has('zero'));
                const isFailing = scope.dialects.some(({ options }) => options.pipefail) && others.some(({ ends }) => ends.has('nonzero'));
                return ControlFlow.join([isPassing ? ended : ended.route({ zero: ControlFlow.fail }), ...(isFailing ? [ControlFlow.fail(scope)] : [])]);
            },
        );

// --- [NESTING]

const flatten = (invocations: readonly Invocation[]): readonly Invocation[] => invocations.flatMap((invocation) => [invocation, ...flatten(invocation.inner)]);
const nest = Effect.fnUntraced(function* (invocation: Invocation, scope: Scope, context: AnalysisContext): Effect.fn.Return<Invocation, ShellError> {
    const { arguments: args, stdin, words } = invocation;
    const name = Option.getOrElse(invocation.name, () => '');
    const isMoved = args.collect('directory').length > 0;
    const assignedScope = invocation.assigns.reduce((from, { name: key, value }) => from.set(key, value.parameter, true), scope);
    const cleared = Option.match(args.cleared, { onNone: () => assignedScope, onSome: (value) => assignedScope.clear(value) });
    const entered = isMoved || Option.isSome(args.host) ? cleared.set('PWD', isMoved ? Parameter.from(args.folder.text) : Parameter.unknown()) : cleared;
    const environment = args.environment.reduce((from, [key, value]) => from.set(key, value, true), entered);
    const remote = Option.orElse(Option.map(args.host, Struct.get('field')), () => context.remote);
    const inside = context.with({ remote }).enter(Invocation.EvaluationContext.Wrapper({ name })).set({ stage: Option.none(), background: false });
    const isFed = Option.exists(args.input, ({ roles }) => roles.includes('command'));
    const wrapped = inside.set({ stdin: isFed ? Invocation.Stdin.Closed() : stdin });
    const commands = yield* Effect.forEach(args.commands, (command) => {
        const parts = { stmt: invocation.stmt, words: command, redirections: invocation.redirections };
        return Option.match(Option.flatMap(Array.head(command), Struct.get('program')), {
            onNone: () => Effect.succeed(wrapped.invoke(parts, entered, unknownProgram)),
            onSome: (program) => Effect.flatMap(context.services.findUsage(program), (usage) => nest(wrapped.invoke(parts, entered, Invocation.Program.External({ name: program }), usage), environment, wrapped)),
        });
    });
    const shell = Option.getOrElse(Option.flatMap(Array.head(words), Struct.get('text')), () => name);
    const bodies = yield* Effect.forEach(
        args.sources,
        Effect.fnUntraced(function* ({ from, isShell, commandName, operands }) {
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
const framesOf = ({ text }: Field) => Option.toArray(text).map((path) => Invocation.EvaluationContext.File({ path }));

// --- [CALLS]

type Call = (invocation: Invocation, scope: Scope, context: AnalysisContext) => Effect.Effect<ControlFlow, ShellError>;
const spawn: Call = Effect.fnUntraced(function* (invocation, scope, context) {
    const { printed, flow } = Option.match(
        Option.filter(invocation.name, () => invocation.program._tag === 'Builtin'),
        { onNone: () => ({ printed: Option.none(), flow: ControlFlow.unknownStatus(scope) }), onSome: (name) => runBuiltin(name, invocation, scope, context) },
    );
    const nested = yield* nest(invocation, scope, context);
    yield* Effect.andThen(context.record(invocation, printed), context.emit(nested));
    return flow;
});
const chdir: Call = Effect.fnUntraced(function* (invocation, scope, context) {
    const directories = Option.filter(invocation.args, (args) => args.length <= 1 && !args.some(String.startsWith('-')));
    const target = Option.flatMap(directories, ([directory]) => Option.orElse(Option.fromUndefinedOr(directory), () => scope.get('HOME').text));
    const base = Option.exists(target, String.startsWith('/')) ? Option.some('/') : scope.get('PWD').text;
    const folder = Option.flatMap(Option.all([target, base]), ([directory, from]) => Field.known(directory).resolve(Field.known(from)).text);
    const isEntered = Option.isSome(folder) && Option.isNone(context.remote) && (yield* context.services.directory(folder.value));
    yield* context.emit(invocation);
    const entered = ControlFlow.succeed(scope.set('OLDPWD', scope.get('PWD')).set('PWD', Parameter.from(folder)));
    return isEntered ? entered : ControlFlow.join([entered, ControlFlow.fail(scope)]);
});
const include: Call = Effect.fnUntraced(function* (invocation, scope, context) {
    const [file] = invocation.arguments.files;
    const opened = file === undefined ? Option.none() : yield* context.open(yield* context.fetch(file.path), Option.some(context.script.dialect));
    yield* context.emit(new Invocation({ ...invocation, opaque: Option.isNone(opened) }));
    const operands = file?.operands ?? [];
    const passed = scope.dialect.isPosix ? Option.none() : CommandWord.positional(operands);
    const enter = (body: AnalysisContext) => run(body.script.tree.syntax.stmts)(operands.length === 0 ? scope : scope.withPositional(passed), body.with({ loops: scope.dialect.isZsh ? 0 : context.loops, isReturnAllowed: true }).enter(...(file === undefined ? [] : framesOf(file.path))));
    const flow = yield* Option.match(opened, { onNone: () => Effect.succeed(ControlFlow.unknownStatus(scope.havoc())), onSome: enter });
    return flow.settleStatus('returns').map((after) => (operands.length === 0 || Option.isNone(opened) ? after : after.withPositional(scope.positional)));
});
const evaluate = (enter: (scope: Scope) => Scope, leave: (flow: ControlFlow, scope: Scope) => ControlFlow): Call =>
    Effect.fnUntraced(function* (invocation, scope, context) {
        const source = Array.match(invocation.arguments.sources, { onEmpty: () => Option.some(''), onNonEmpty: ([{ from }]) => (from._tag === 'Text' ? from.text : Option.none()) });
        const opened = yield* context.open(source, Option.some(context.script.dialect));
        const unread = context.invoke({ ...invocation, words: [], assigns: [] }, scope, Invocation.Program.Unknown({ origin: Origin.Script() }));
        yield* context.emit(invocation, ...(Option.isNone(opened) ? [unread] : []));
        const flow = yield* Option.match(opened, { onNone: () => Effect.succeed(ControlFlow.unknownStatus(scope.havoc())), onSome: (body) => run(body.script.tree.syntax.stmts)(enter(scope), body.enter(Invocation.EvaluationContext.Eval())) });
        return leave(flow, scope);
    });
const runNamedBuiltin: Call = Effect.fnUntraced(function* (invocation, scope, context) {
    const [words = []] = invocation.arguments.commands;
    const name = Option.getOrElse(Option.flatMap(Array.head(words), Struct.get('text')), () => '');
    const usage = yield* context.services.findUsage(name);
    const inner = context.invoke({ ...invocation, words }, scope, Invocation.Program.Builtin({ name }), usage);
    const captured = context.capture((inside) => callBuiltin(name)(inner, scope, inside)).pipe(Effect.tap(([, invocations]) => context.emit(new Invocation({ ...invocation, inner: invocations }))));
    return yield* context.script.dialect.builtins.has(name) ? Effect.map(captured, ([flow]) => flow) : spawn(invocation, scope, context);
});
const calls: Record.ReadonlyRecord<string, Call> = {
    cd: chdir,
    chdir,
    pushd: (invocation, scope, context) => (Option.exists(invocation.args, Predicate.isTupleOf(1)) ? chdir : spawn)(invocation, scope, context),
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
const callBuiltin = (name: string): Call => Option.getOrElse(Record.get(calls, name), () => spawn);
const call = Effect.fnUntraced(function* (name: string, command: Parameters<AnalysisContext['invoke']>[0], scope: Scope, context: AnalysisContext): Effect.fn.Return<ControlFlow, ShellError> {
    const { dialect } = scope;
    const isBuiltin = context.script.dialect.builtins.has(name);
    const short = isBuiltin ? name : Option.getOrElse(Option.flatMap(Array.head(command.words), Struct.get('program')), () => name);
    const usage = yield* context.services.findUsage(short);
    const program = isBuiltin ? Invocation.Program.Builtin({ name }) : Invocation.Program.External({ name: short });
    const lent = dialect.isZsh ? [] : (command.assigns ?? []).map((assigned) => assigned.name);
    const flows = yield* Effect.forEach(
        scope.functions.get(name),
        Option.match({
            onNone: () => (isBuiltin ? callBuiltin(name) : spawn)(context.invoke(command, scope, program, usage), scope, context),
            onSome: ({ body, script }) => {
                const isRecursive = context.calls.has(body);
                const inside = context.with({ script, calls: new Set([...context.calls, body]), loops: dialect.isZsh ? context.loops : 0, isReturnAllowed: true }).enter(Invocation.EvaluationContext.Function({ name }));
                const called = Effect.map(perform(body)(scope.call(CommandWord.positional(command.words.slice(1)), lent), inside), (flow) => flow.settleStatus('returns').map((after) => after.return(scope)));
                const kind = isRecursive ? Invocation.Program.Unknown({ origin: Origin.Recursion() }) : Invocation.Program.Function({ name });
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
        Effect.fnUntraced(function* (from, inside) {
            const { scope: read, words, isFailed } = inside.words(expr.args, from);
            const [after, assigned] = Array.mapAccum(expr.assigns, read, (scope, assign) => {
                const assignment = inside.assign(assign, scope);
                const isExported = words.length > 0 || scope.dialect.options.allexport || scope.variables.get(assignment.name).exported;
                return [assignment.scope.set(assignment.name, assignment.apply(assignment.scope.get(assignment.name)), isExported), assignment];
            });
            const redirections = inside.redirect(stmt.redirs, from);
            const commandContext = inside.feed(redirections);
            const command = { stmt, words, assigns: assigned.map(({ name, word }) => ({ name, value: word })), redirections };
            const isSubstituted = expr.assigns.some((assign) => inside.script.tree.reads(assign).substitutions.length > 0);
            const guess = Effect.suspend(() => {
                const invocation = commandContext.invoke(command, after, unknownProgram);
                return Effect.as(Effect.andThen(commandContext.emit(invocation), commandContext.record(invocation)), ControlFlow.unknownStatus(after.havoc()));
            });
            const name = Option.flatMap(Array.head(words), Struct.get('text'));
            const isKept = after.dialect.options.posix && Option.exists(name, (called) => special.has(called) && after.functions.get(called).every(Option.isNone));
            const called = Effect.map(Option.match(name, { onNone: () => guess, onSome: (text) => call(text, command, after, commandContext) }), (flow) => (isKept ? flow : flow.map((ended) => ended.restore(assigned.map(Struct.get('name')), read))));
            const assigns = Effect.as(open(commandContext, redirections, stmt, after), isSubstituted ? ControlFlow.unknownStatus(after) : ControlFlow.succeed(after));
            const isRefused = (words.length === 0 || !from.dialect.isBash) && assigned.some(({ name: assignedName }) => Option.contains(read.variables.get(assignedName).readonly, true));
            return isFailed || isRefused || assigned.some(Struct.get('isFailed')) ? ControlFlow.of('exits', after.withStatus(Scope.failed)) : yield* words.length === 0 ? assigns : called;
        }),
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
        Effect.fnUntraced(function* (from, inside) {
            const [after, declared] = Array.mapAccum(args, from, (scope, arg) => {
                const assignment = inside.assign(arg, scope);
                const plain = inside.words(arg.name === null ? Array.fromNullishOr(arg.value) : [], scope);
                return arg.name === null ? [plain.scope, plain.words.map((word) => ({ word, assignments: [] }))] : [assignment.scope, [{ word: assignment.word.after(assignment.naked ? assignment.name : `${assignment.name}=`), assignments: [assignment] }]];
            });
            const words = declared.flat();
            const command = { stmt, words: [CommandWord.of(name), ...words.map(Struct.get('word'))], redirections: inside.redirect(stmt.redirs, from) };
            const invocation = inside.invoke(command, from, Invocation.Program.Builtin({ name }), yield* inside.services.findUsage(name));
            yield* Effect.andThen(inside.emit(invocation), inside.record(invocation));
            return runBuiltin(name, invocation, after, inside, new Map(words.flatMap(({ word, assignments }) => assignments.map((assignment) => [word, assignment] as const)))).flow;
        }),
        ['PWD'],
    );
};
const choose = (word: Word | null, [item, ...rest]: readonly CaseItem[], otherwise = pass): Step => {
    const meets = (patterns: readonly Word[]) =>
        still(
            concretize([word], (scope, context) => {
                const [, [subject]] = context.expand(Array.fromNullishOr(word), scope);
                return matches(patterns, (pattern) => Option.flatMap(subject?.text ?? Option.none(), (text) => pattern.matches(text)))(scope, context);
            }),
        );
    return item === undefined ? otherwise : branch(meets(item.patterns), take(word, item, rest), choose(word, rest, otherwise));
};
const take = (word: Word | null, { op, stmts }: CaseItem, rest: readonly CaseItem[]): Step => {
    const [next, ...others] = rest;
    const fallthrough = next === undefined ? keep : take(word, next, others);
    return op === CaseOperator.Break ? run(stmts) : sequence([run(stmts), op === CaseOperator.Fallthrough ? fallthrough : choose(word, rest, keep)]);
};
const iterate = (clause: Extract<Command, { readonly type: 'ForClause' }>): Step => {
    const { loop: iteration, select } = clause;
    const each = ({ name, names, inPos, items }: Extract<typeof iteration, { readonly type: 'WordIter' }>) => {
        const variables = Array.dedupe([...Array.fromNullishOr(name), ...names].map(({ value }) => value));
        return concretize(items, (from, inside) => {
            const { words } = inside.words(items, from);
            const isListed = items.length > 0 || inPos.line > 0;
            const origins = isListed ? words.flatMap(({ field }) => Array.fromIterable(field.origins)) : from.get('@').origins;
            const listed = isListed ? CommandWord.positional(words) : from.positional;
            const groups = select ? Option.none() : Option.map(listed, Array.chunksOf(Math.max(variables.length, 1)));
            const bind = (scope: Scope, round: Option.Option<number>) => {
                const group = Option.zipWith(groups, round, (all, index) => all[index] ?? []);
                return variables.reduce((bound, variable, index) => bound.set(variable, Option.match(group, { onNone: () => Parameter.unknown(origins), onSome: (parameters) => parameters[index] ?? Parameter.of('') })), scope);
            };
            return loop(clause, rounds(Option.map(groups, Array.length), bind), { counts: true })(from, inside);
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
                { after: (next, inside) => inside.calculate(post, next).scope },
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
        BinaryCmd: (binary) => (pipes.has(binary.op) ? pipe([binary.x, binary.y].flatMap(Array.fromNullishOr).flatMap(stages), binary) : chain(binary.op, run([binary.x]), run([binary.y]))),
        IfClause: (clause, _, stmt) => branch(sequence(clause.cond.map(perform)), run(clause.then), clause.else === null ? pass : dispatch(clause.else, stmt)),
        WhileClause: (clause) => {
            const tested = guard(run(clause.cond), (flow) => (clause.until ? flow.route({ zero: (met) => ControlFlow.of('nonzero', met), nonzero: (unmet) => ControlFlow.of('zero', unmet) }) : flow));
            return loop(clause, () => tested);
        },
        ForClause: (clause) => iterate(clause),
        RepeatClause: (clause) => concretize([clause.count], (scope, context) => loop(clause, rounds(Option.map(context.calculate(clause.count, scope).text, Number.Number)), { counts: true })(scope, context)),
        CaseClause: ({ word, items }) => choose(word, items),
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
        CoprocClause: (clause) =>
            alter(
                run([clause.stmt]),
                (_, scope) => ControlFlow.succeed(scope),
                (context, { dialect }) => context.detach(dialect).set({ background: true }),
            ),
        TryClause:
            ({ try: tried, always }) =>
            (scope, context) =>
                Effect.flatMap(run(tried?.stmts ?? [])(scope, context), (flow) => {
                    const ended = flow.reach(...flow.ends.keys());
                    return always === null || Option.isNone(ended) ? Effect.succeed(flow) : Effect.map(run(always.stmts)(ended.value, context), (after) => ControlFlow.join([flow.route({ zero: () => ControlFlow.none, nonzero: () => ControlFlow.none }), after]));
                }),
    }),
);

const analyze = Effect.fnUntraced(function* (script: Script, services: AnalysisContext['services']) {
    const [flow, invocations] = yield* (yield* AnalysisContext.start(script, services)).capture((context) => run(script.tree.syntax.stmts)(script.scope, context));
    return { invocations: flatten(invocations), after: flow.reach('zero', 'nonzero', 'returns') };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { analyze };
