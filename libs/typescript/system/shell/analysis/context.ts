import { Array, Cache, type Cause, Chunk, Data, Effect, Equal, Function, HashMap, HashSet, Iterable, Match, MutableRef, Number, Option, Predicate, type Record, Ref, String, Struct, UndefinedOr } from 'effect';
import { type Assign, BinCmdOperator, type Node, ProcOperator, type Redirect, RedirOperator, type Stmt, type Word } from 'sh-syntax';
import { Arguments } from '#/analysis/arguments';
import { CommandWord } from '#/analysis/command-word';
import { ControlFlow } from '#/analysis/control-flow';
import { Invocation } from '#/analysis/invocation';
import type { ShellError } from '#/errors';
import type { Expansion } from '#/evaluation/expansion';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import type { Scope } from '#/evaluation/scope';
import type { Usage } from '#/programs/usage';
import type { Dialect } from '#/syntax/dialect';
import type { Script } from '#/syntax/script';

// --- [VALUES] --------------------------------------------------------------------------

const input = { descriptors: ['0'], modes: ['read'] } as const;
const standardOutput = { descriptors: ['1'], modes: ['write'] } as const;
const appendedOutput = { ...standardOutput, modes: ['write', 'append'] } as const;
const stdoutAndStderr = ['1', '2'] as const;
const closed = Equal.byReferenceUnsafe<Descriptor>({ stdin: { _tag: 'Closed' }, outputs: [] });
const inherited: Descriptor = { stdin: { _tag: 'Inherited' }, outputs: [] };
const duplication = /^(?<descriptor>\d+)(?<move>-)?$/v;
const operators: Record<RedirOperator, Pick<Redirection, 'descriptors' | 'modes'> & { readonly feeds?: (text: string) => string }> = {
    [RedirOperator.RdrIn]: input,
    [RedirOperator.RdrInOut]: { ...input, modes: ['read', 'write'] },
    [RedirOperator.DplIn]: { ...input, modes: ['duplicate'] },
    [RedirOperator.Hdoc]: { ...input, modes: ['here-document'], feeds: Function.identity },
    [RedirOperator.DashHdoc]: { ...input, modes: ['here-document'], feeds: String.replaceAll(/^\t+/gmv, '') },
    [RedirOperator.WordHdoc]: { ...input, modes: ['here-document'], feeds: (text) => `${text}\n` },
    [RedirOperator.DplOut]: { ...standardOutput, modes: ['duplicate'] },
    [RedirOperator.RdrOut]: standardOutput,
    [RedirOperator.ClbOut]: standardOutput,
    [RedirOperator.AppOut]: appendedOutput,
    [RedirOperator.AppClob]: appendedOutput,
    [RedirOperator.RdrAll]: { ...standardOutput, descriptors: stdoutAndStderr },
    [RedirOperator.RdrAllClob]: { ...standardOutput, descriptors: stdoutAndStderr },
    [RedirOperator.AppAll]: { ...appendedOutput, descriptors: stdoutAndStderr },
    [RedirOperator.AppAllClob]: { ...appendedOutput, descriptors: stdoutAndStderr },
};

// --- [TYPES] ---------------------------------------------------------------------------

type Redirection = Invocation['redirections'][number];
type Descriptor = { readonly stdin: Invocation['stdin']; readonly outputs: readonly (Invocation['pipes'][number] | { readonly file: string; readonly append: boolean; readonly cursor: symbol | undefined })[]; readonly cursor?: symbol; readonly aliases?: readonly symbol[] };
type Programs = NonNullable<Parameters<typeof Expansion.of>[1]['programs']>;

class AnalysisContext extends Data.Class<{
    readonly services: {
        readonly parse: (source: string, dialect: Dialect) => Effect.Effect<Script, ShellError>;
        readonly probe: (shell: string, environment: Record.ReadonlyRecord<string, string>) => Effect.Effect<Option.Option<Dialect>>;
        readonly read: (path: string) => Effect.Effect<Option.Option<string>, Cause.NoSuchElementError>;
        readonly directory: (path: string) => Effect.Effect<boolean>;
        readonly findUsage: (program: string) => Effect.Effect<Option.Option<Usage>, ShellError>;
    };
    readonly scope: Scope;
    readonly files: HashMap.HashMap<string, Option.Option<string>>;
    readonly positions: HashMap.HashMap<symbol, Option.Option<number>>;
    readonly saved: AnalysisContext['positions'];
    readonly substitute: (context: AnalysisContext, body: Parameters<Programs>[0]) => Effect.Effect<Omit<ReturnType<Programs>, 'scope'> & { readonly returned: Option.Option<AnalysisContext>; readonly interrupted: ControlFlow }, ShellError>;
    readonly pending: { readonly flow: ControlFlow; readonly stopped: boolean } | undefined;
    readonly lastSubstitution: Parameter;
    readonly persistent: boolean;
    readonly invocations: Ref.Ref<Chunk.Chunk<Invocation>>;
    readonly loopedCommands: Ref.Ref<number>;
    readonly script: Script;
    readonly remote: Option.Option<Field>;
    readonly openScripts: ReadonlySet<Script>;
    readonly expandedAliases: ReadonlySet<string>;
    readonly calls: ReadonlySet<Stmt>;
    readonly isErrexitIgnored: boolean;
    readonly loops: number;
    readonly isReturnAllowed: boolean;
    readonly placement: Pick<Invocation, 'contexts' | 'stage' | 'background' | 'loop'>;
    readonly descriptors: HashMap.HashMap<string, Descriptor>;
    readonly pipeStderr: boolean;
}> {
    static initial(scope: Scope) {
        return { scope, files: HashMap.empty<string, Option.Option<string>>(), positions: HashMap.empty<symbol, Option.Option<number>>(), descriptors: HashMap.empty<string, Descriptor>() };
    }

    static readonly start = Effect.fnUntraced(function* (script: Script, services: AnalysisContext['services'], substitute: AnalysisContext['substitute'], state: AnalysisContext['state']) {
        const [invocations, loopedCommands, parsed] = yield* Effect.all([Ref.make(Chunk.empty<Invocation>()), Ref.make(0), Cache.make({ capacity: Infinity, lookup: ({ source, dialect }: { readonly source: string; readonly dialect: Dialect }) => services.parse(source, dialect) })]);
        return new AnalysisContext({
            services: { ...services, parse: (source, dialect) => Cache.get(parsed, { source, dialect }) },
            ...state,
            saved: HashMap.empty(),
            substitute,
            pending: undefined,
            lastSubstitution: ControlFlow.success,
            persistent: false,
            invocations,
            loopedCommands,
            script,
            remote: Option.none(),
            openScripts: new Set([script]),
            expandedAliases: new Set(),
            calls: new Set(),
            isErrexitIgnored: false,
            loops: 0,
            isReturnAllowed: false,
            placement: { contexts: [], stage: Option.none(), background: false, loop: Option.none() },
            pipeStderr: false,
        });
    });

    // --- [EXECUTION]

    get state(): ReturnType<typeof AnalysisContext.initial> {
        return Struct.pick(this, ['scope', 'files', 'positions', 'descriptors']);
    }

    with(change: Partial<ConstructorParameters<typeof AnalysisContext>[0]>): AnalysisContext {
        return Struct.keys(change).every((key) => this[key] === change[key]) ? this : new AnalysisContext({ ...this, ...change });
    }

    withStatus(status: Parameter, scope = this.scope): AnalysisContext {
        return this.with({ scope: scope.withStatus(status) });
    }

    inherit({ files, positions }: AnalysisContext): AnalysisContext {
        return this.with({ files, positions: positions === this.positions ? positions : HashMap.filter(positions, (_, id) => HashMap.has(this.positions, id)) });
    }

    join(that: AnalysisContext, thresholds?: ReadonlySet<string>): AnalysisContext {
        const scope = this.scope.join(that.scope, thresholds);
        const positions =
            this.positions === that.positions
                ? this.positions
                : HashMap.reduce(this.positions, this.positions, (all, prior, id) => {
                      const next = HashMap.get(that.positions, id);
                      return Option.match(next, { onNone: () => HashMap.remove(all, id), onSome: (value) => (Equal.equals(prior, value) ? all : HashMap.set(all, id, Option.none<number>())) });
                  });
        const descriptors = merge(this.descriptors, that.descriptors, (left = inherited, right = inherited): Descriptor => {
            const channels = [left, right];
            const aliases = Array.dedupe(channels.flatMap(handles)).filter((id) => HashMap.has(positions, id));
            const outputs = Array.dedupe(channels.flatMap((item) => item.outputs.map((target) => ('file' in target ? { ...target, cursor: undefined } : target))));
            return { stdin: inherited.stdin, outputs, aliases };
        });
        const files = merge(this.files, that.files, Option.none<string>);
        return this.with({ scope, descriptors, positions, files });
    }

    withPlacement({ stdin, ...placement }: Partial<AnalysisContext['placement'] & Pick<Invocation, 'stdin'>>): AnalysisContext {
        const descriptors = stdin === undefined || Equal.equals(stdin, this.stdinAt()) ? this.descriptors : HashMap.set(this.descriptors, '0', { ...closed, stdin });
        return this.with({ descriptors, placement: { ...this.placement, ...placement } });
    }

    enter(...frames: Invocation['contexts']): AnalysisContext {
        return this.withPlacement({ contexts: [...frames, ...this.placement.contexts] });
    }

    substitution(body: Parameters<Programs>[0]): AnalysisContext {
        const reads = body.type === 'ProcSubst' && body.op === ProcOperator.CmdOut;
        const descriptors = body.type === 'CmdSubst' && body.replyVar ? this.descriptors : HashMap.remove(this.descriptors, reads ? '0' : '1');
        return this.with({ descriptors, saved: this.positions, pipeStderr: false, placement: { ...this.placement, stage: Option.none(), contexts: [{ _tag: 'Substitution' }, ...this.placement.contexts] } });
    }

    pipeline(stage: Option.Option.Value<Invocation['stage']>, outgoing: BinCmdOperator | undefined): AnalysisContext {
        const { script } = this;
        const { pipeline, index } = stage;
        const stdin: Invocation['stdin'] = { _tag: 'Piped', script, pipeline, index: index - 1 };
        const inputs = index === 0 ? this.descriptors : HashMap.set(this.descriptors, '0', { ...closed, stdin });
        const descriptors = outgoing === undefined ? inputs : HashMap.set(inputs, '1', { ...closed, outputs: [{ script, pipeline, index }] });
        return this.with({ descriptors, saved: this.positions, pipeStderr: outgoing === BinCmdOperator.PipeAll, placement: { ...this.placement, stage: Option.some(stage) } });
    }

    loop(clause: Node, condition: boolean): AnalysisContext {
        return this.with({ loops: this.loops + 1, isErrexitIgnored: this.isErrexitIgnored || condition }).withPlacement({ loop: Option.some({ script: this.script, clause: Equal.byReferenceUnsafe(clause), condition }) });
    }

    detach(): AnalysisContext {
        return this.with({ saved: this.positions, loops: this.scope.dialect.isBash ? 0 : this.loops });
    }

    open(source: Option.Option<string>, dialect: Option.Option<Dialect>): Effect.Effect<Option.Option<AnalysisContext>> {
        const parsed = Option.match(Option.all([source, dialect]), { onNone: () => Effect.succeedNone, onSome: ([text, spoken]) => Effect.option(this.services.parse(text, spoken)) });
        return Effect.map(parsed, (parsedScript) =>
            Option.map(
                Option.filter(parsedScript, (script) => !this.openScripts.has(script)),
                (script) => this.with({ script, openScripts: new Set([...this.openScripts, script]) }),
            ),
        );
    }

    // --- [INVOCATIONS]

    emit(...invocations: readonly Invocation[]): Effect.Effect<void> {
        return Ref.update(this.invocations, Chunk.appendAll(Chunk.fromIterable(invocations)));
    }

    capture<A, E>(work: (context: AnalysisContext) => Effect.Effect<A, E>): Effect.Effect<readonly [A, readonly Invocation[]], E> {
        return Effect.flatMap(Ref.make(Chunk.empty<Invocation>()), (invocations) => Effect.zip(work(this.with({ invocations })), Effect.map(Ref.get(invocations), Array.dedupe)));
    }

    invoke(command: Pick<Invocation, 'stmt' | 'words' | 'redirections'> & Partial<Pick<Invocation, 'assigns'>>, program: Invocation['program'], usage: Option.Option<Usage> = Option.none()): Invocation {
        const { cwd } = this.scope;
        const args = Arguments.parse(usage, command.words, cwd);
        const opaque = Match.valueTags(program, { Function: Function.constFalse, Builtin: () => args.opaque && Option.isSome(Option.flatMap(usage, Struct.get('operands'))), External: () => args.opaque, Shell: Function.constFalse, Unknown: Function.constTrue });
        return new Invocation({
            assigns: [],
            ...command,
            ...this.placement,
            stmt: Equal.byReferenceUnsafe(command.stmt),
            script: this.script,
            program,
            stdin: this.stdinAt(),
            pipes: Array.dedupe(stdoutAndStderr.flatMap((fd) => this.#descriptor(fd).outputs.filter((target) => 'pipeline' in target))),
            arguments: args,
            opaque,
            inner: [],
            host: Option.isSome(this.remote) ? { _tag: 'Remote', name: this.remote.value } : { _tag: 'Local', cwd },
        });
    }

    // --- [LOOPS]

    get loopLimitReached(): Effect.Effect<boolean> {
        return Effect.map(Ref.get(this.loopedCommands), (count) => count >= this.scope.limits.maxLoopedCommands);
    }

    alternatives(names: readonly string[]): Effect.Effect<readonly AnalysisContext[]> {
        const scopes = this.scope.split(names);
        return Effect.as(
            Option.isNone(this.placement.loop) ? Effect.void : Ref.update(this.loopedCommands, Number.sum(scopes.length)),
            scopes.map((scope) => this.with({ scope, lastSubstitution: ControlFlow.success })),
        );
    }

    // --- [WORDS]

    resume(step: (context: AnalysisContext) => Effect.Effect<ControlFlow, ShellError>): Effect.Effect<ControlFlow, ShellError> {
        return UndefinedOr.match(this.pending, { onUndefined: () => step(this), onDefined: ({ flow, stopped }) => (stopped ? Effect.succeed(flow) : Effect.map(step(this.with({ pending: undefined })), (next) => ControlFlow.join([flow, next]))) });
    }

    #resolve(read: (programs: Programs) => Expansion) {
        const evaluate = Effect.fnUntraced(function* (context: AnalysisContext, known: readonly ReturnType<Programs>[]): Effect.fn.Return<{ readonly context: AnalysisContext; readonly expansion: Expansion }, ShellError> {
            const request = MutableRef.make<Parameters<Programs> | undefined>(undefined);
            const answers = known.values();
            const ask: Programs = (...args) => {
                MutableRef.compareAndSet(request, undefined, args);
                return { scope: args[1].fail(Origin.Substitution({ programs: [] }), true), labels: [] };
            };
            const expansion = read((...args) => answers.next().value ?? ask(...args));
            const pending = context.pending?.stopped === true ? undefined : MutableRef.get(request);
            const resume = Effect.fnUntraced(function* ([body, scope, conditional = false]: Parameters<Programs>) {
                const { returned, interrupted, ...answer } = yield* context.substitute(context.with({ scope, pending: undefined }), body);
                const after = Option.getOrElse(returned, () => context);
                const lastSubstitution = conditional && !Equal.equals(after.lastSubstitution, context.lastSubstitution) ? Parameter.unknown() : after.lastSubstitution;
                const next = conditional ? context.join(after).with({ lastSubstitution }) : after;
                const stopped = !conditional && Option.isNone(returned);
                const flow = ControlFlow.join([context.pending?.flow ?? ControlFlow.none, interrupted]);
                const current = stopped || !HashMap.isEmpty(flow.ends) ? next.with({ pending: { flow, stopped } }) : next;
                const result = Option.isSome(returned) ? after.scope : scope.fail(Origin.Substitution({ programs: answer.labels }), true);
                return yield* evaluate(current, [...known, { ...answer, scope: result }]);
            });
            return pending === undefined ? { context: context.with({ scope: expansion.scope }), expansion } : yield* resume(pending);
        });
        return evaluate(this, []);
    }

    calculate(node: Parameters<Script['calculate']>[0]) {
        return this.#resolve((programs) => this.script.calculate(node, { scope: this.scope, programs }));
    }

    expand(word: Word) {
        return this.#resolve((programs) => this.script.expand(word, { scope: this.scope, programs }));
    }

    static expandAll<A, S>(items: readonly A[], initial: S, expand: (state: S, item: A) => Effect.Effect<S & { readonly isFailed: boolean }, ShellError>) {
        const start = { ...initial, isFailed: false };
        const advance = (state: typeof start, index: number): Effect.Effect<typeof start, ShellError> => {
            const item = items[index];
            return state.isFailed || item === undefined ? Effect.succeed(state) : Effect.flatMap(expand(state, item), (next) => advance(next, index + 1));
        };
        return advance(start, 0);
    }

    words(this: AnalysisContext, words: readonly Word[]) {
        const expanded = AnalysisContext.expandAll(words, { context: this, words: Chunk.empty<CommandWord>() }, (state, word) =>
            Effect.map(state.context.expand(word), ({ context, expansion }) => ({ context, words: Chunk.appendAll(state.words, Chunk.fromIterable(CommandWord.fromExpansion(expansion, word))), isFailed: Option.isSome(expansion.failed) })),
        );
        return Effect.map(expanded, (state) => ({ ...state, words: Chunk.toReadonlyArray(state.words) }));
    }

    assign(this: AnalysisContext, assignment: Assign) {
        const { name, array, index, append, naked } = assignment;
        const { dialect } = this.scope;
        const elements: readonly Pick<Assign, 'value' | 'index'>[] = array?.elems ?? [assignment];
        const initial = { context: this, entries: Chunk.empty<readonly [Option.Option<bigint> | undefined, CommandWord]>() };
        const element = Effect.fnUntraced(function* (state: typeof initial, item: (typeof elements)[number]) {
            const { context, words, isFailed } = yield* state.context.words(Array.fromNullishOr(item.value));
            const subscript = isFailed || item.index === null ? undefined : yield* context.calculate(item.index);
            const position = subscript === undefined ? undefined : Option.map(subscript.expansion.text, BigInt);
            const values = item.value === null ? [CommandWord.of('')] : words;
            const entries = Chunk.appendAll(state.entries, Chunk.fromIterable(values.map((word, offset) => [offset === 0 ? position : undefined, word] as const)));
            return { context: subscript?.context ?? context, entries, isFailed: isFailed || Option.isSome(subscript?.expansion.failed ?? Option.none()) };
        });
        return Effect.map(AnalysisContext.expandAll(elements, initial, element), ({ context, entries, isFailed }) => {
            const values = Chunk.toReadonlyArray(entries);
            const [place = Option.some(0n), word] = values[0] ?? [undefined, CommandWord.of('')];
            const items = values.map(([slot, value]) => [slot, value.parameter] as const);
            const compound = (current: Parameter) => (append || (current.list && Option.isNone(current.slots)) ? current : Parameter.unset).assign(items, dialect);
            const assign = (current: Parameter, integer: Option.Option<boolean>) => {
                const indexed = index !== null || (current.list && !dialect.isZsh);
                const existing = indexed ? current.index(place, dialect) : current;
                const sum = () =>
                    Parameter.from(
                        Option.zipWith(existing.items, word.text, ([base = ''], addition) => `(${base || '0'})+(${addition || '0'})`),
                        word.field.origins,
                    );
                const extend = () => Option.match(integer, { onNone: () => existing.append(word.parameter).toUnknown(), onSome: (numeric) => (numeric ? sum() : existing.append(word.parameter)) });
                const value = append ? extend() : word.parameter;
                return indexed ? current.put(place, value, false, dialect) : value;
            };
            const apply = array === null ? assign : compound;
            return { context, name: name?.value ?? '', naked, isFailed, word: array === null ? word : CommandWord.inexact(Field.unknown(...items.flatMap(([, value]) => Array.fromIterable(value.origins)))), apply: naked ? Function.identity<Parameter> : apply };
        });
    }

    // --- [REDIRECTIONS]

    redirect(redirs: readonly Redirect[]) {
        const initial = { context: this.with({ saved: this.positions }), opened: HashSet.empty<string>(), redirections: Chunk.empty<Redirection>() };
        const multios = this.scope.isEnabled('multios');
        const apply = Effect.fnUntraced(function* (state: typeof initial, { op, n }: Redirect, field: Field) {
            const { opened, redirections, context } = state;
            const spelling = Option.getOrUndefined(field.text);
            const source = spelling !== undefined && operators[op].modes.includes('duplicate') ? duplication.exec(spelling)?.groups : undefined;
            const close = spelling === '-';
            const coprocess = spelling === 'p' && !context.scope.dialect.isBash;
            const both = op === RedirOperator.DplOut && n === null && spelling !== undefined && source === undefined && !close && !coprocess;
            const { descriptors, modes, feeds } = operators[both ? RedirOperator.RdrAll : op];
            const copy = modes.includes('duplicate');
            const target = copy || feeds !== undefined ? field : field.resolve(context.scope.cwd);
            const destinations = n === null ? descriptors : [descriptorNumber(n.value)];
            const text = feeds === undefined ? Option.none<string>() : Option.map(field.text, feeds);
            const redirect: Redirection = { descriptors: destinations, modes, target: Option.some(target), text };
            const from = source?.['descriptor'];
            const donor = from === undefined ? inherited : context.#descriptor(from);
            const fails = copy && !close && (donor === closed || (from === undefined && spelling !== undefined && !coprocess));
            const read = modes.includes('read');
            const device = Option.contains(target.text, '/dev/null');
            const file = modes.includes('write') && !device && Option.isNone(context.remote) ? Option.getOrUndefined(target.text) : undefined;
            const contents = read && device ? Option.some('') : text;
            const stdin: Invocation['stdin'] = read && !device ? { _tag: 'File', path: target } : closed.stdin;
            const supplied: Invocation['stdin'] = feeds !== undefined || Option.isSome(contents) ? { _tag: 'Text', text: contents } : stdin;
            const append = modes.includes('append');
            const prior = file !== undefined && (read || append) ? yield* context.#load(file, Option.some('')) : Option.some('');
            const cursor = Symbol(destinations.join(','));
            const duplicated = close ? closed : donor;
            const channel: Descriptor = copy ? duplicated : { stdin: supplied, outputs: file === undefined ? [] : [{ file, append, cursor }], cursor };
            const files = file === undefined ? context.files : HashMap.set(context.files, file, prior);
            const current = context.with({ files, positions: copy ? context.positions : HashMap.set(context.positions, cursor, Option.some(0)) });
            const bindings = yield* Effect.forEach(
                destinations,
                Effect.fnUntraced(function* (fd) {
                    const previous = current.#descriptor(fd);
                    const combine = multios && channel !== closed && previous !== closed && (HashSet.has(opened, fd) || previous.stdin._tag === 'Piped' || previous.outputs.some((path) => 'pipeline' in path));
                    const binding = combine ? yield* current.#combine(previous, channel, fd) : channel;
                    return [fd, binding] as const;
                }),
            );
            const moved = from !== undefined && source?.['move'] !== undefined ? [descriptorNumber(from)] : [];
            const positions = bindings.reduce((map, [, entry]) => (entry.cursor === undefined || entry.cursor === channel.cursor ? map : HashMap.set(map, entry.cursor, Option.some(0))), current.positions);
            const changed = HashMap.setMany(current.descriptors, bindings);
            return fails ? { ...state, isFailed: true } : { context: current.with({ descriptors: moved.reduce((all, fd) => HashMap.set(all, fd, closed), changed), positions }), opened: HashSet.union(opened, HashSet.make(...destinations, ...moved)), redirections: Chunk.append(redirections, redirect), isFailed: false };
        });
        const expand = Effect.fnUntraced(function* (state: typeof initial, redirect: Redirect) {
            const { op, word, hdoc } = redirect;
            const body = op === RedirOperator.Hdoc || op === RedirOperator.DashHdoc;
            const subject = body ? hdoc : word;
            const result = subject === null ? undefined : yield* state.context.expand(subject);
            const after = { ...state, context: result?.context ?? state.context };
            const fields = result?.expansion.fields ?? [body ? Field.known('') : Field.unknown(Origin.Unsupported())];
            return Option.isSome(result?.expansion.failed ?? Option.none()) ? { ...after, isFailed: true } : yield* AnalysisContext.expandAll(fields, after, (current, field) => apply(current, redirect, field));
        });
        const run = AnalysisContext.expandAll(redirs, initial, expand);
        return Effect.map(run, ({ context, opened, redirections, isFailed }) => {
            const pipe = this.pipeStderr && !isFailed;
            const descriptors = pipe ? HashMap.set(context.descriptors, '2', context.#descriptor('1')) : context.descriptors;
            const restore = (after: AnalysisContext) => {
                const temporary = after.persistent ? HashSet.empty<string>() : opened;
                const undo = pipe ? HashSet.add(temporary, '2') : temporary;
                return this.restore(after, undo);
            };
            return { context: context.with({ descriptors, pipeStderr: false }), redirections: Chunk.toReadonlyArray(redirections), isFailed, restore };
        });
    }

    restore(after: AnalysisContext, temporary: Iterable<string>): AnalysisContext {
        const descriptors = Iterable.reduce(temporary, after.descriptors, (all, fd) => HashMap.modifyAt(all, fd, () => HashMap.get(this.descriptors, fd)));
        const retained = () => {
            const referenced = new Set(Iterable.flatMap(HashMap.values(descriptors), handles));
            return HashMap.filter(after.positions, (_, id) => referenced.has(id) || HashMap.has(this.saved, id));
        };
        const positions = after.positions === this.positions && descriptors === this.descriptors ? this.positions : retained();
        return after.with({ descriptors, saved: this.saved, persistent: false, positions });
    }

    #descriptor(fd: string): Descriptor {
        return Option.getOrElse(HashMap.get(this.descriptors, descriptorNumber(fd)), () => inherited);
    }

    #combine(prior: Descriptor, next: Descriptor, fd: string): Effect.Effect<Descriptor> {
        const outputs = [...prior.outputs, ...next.outputs];
        const combined = Effect.zipWith(this.read(prior), this.read(next), (left, right) => Option.zipWith(left, right, String.concat));
        return next.stdin._tag === 'Closed' ? Effect.succeed({ ...next, outputs }) : Effect.map(combined, (text) => ({ stdin: { _tag: 'Text', text }, outputs, cursor: Symbol(fd) }));
    }

    // --- [INPUT]

    stdinAt(fd = '0'): Invocation['stdin'] {
        const { stdin, cursor } = this.#descriptor(fd);
        return stdin._tag === 'Text' ? { ...stdin, text: this.#remaining(stdin.text, cursor) } : stdin;
    }

    #remaining(text: Option.Option<string>, cursor: symbol | undefined) {
        return cursor === undefined ? text : Option.zipWith(text, this.#position(cursor), (value, index) => value.slice(index));
    }

    #position(cursor: symbol) {
        return Option.flatten(HashMap.get(this.positions, cursor));
    }

    read(fd: string | Descriptor = '0'): Effect.Effect<Option.Option<string>> {
        const { stdin, cursor } = Predicate.isString(fd) ? this.#descriptor(fd) : fd;
        const contents = stdin._tag === 'File' ? this.fetch(stdin.path) : Effect.succeed(stdin._tag === 'Text' ? stdin.text : Option.none<string>());
        return Effect.map(contents, (text) => this.#remaining(text, cursor));
    }

    consume(fd: string | undefined, characters: number | undefined): AnalysisContext {
        const channels = fd === undefined ? Iterable.filter(HashMap.values(this.descriptors), ({ stdin }) => stdin._tag !== 'Closed') : [this.#descriptor(fd)];
        const positions = Iterable.reduce(channels, this.positions, (prior, { cursor, aliases = [] }) => {
            const shared = aliases.reduce((all, id) => HashMap.set(all, id, Option.none<number>()), prior);
            return cursor === undefined ? shared : HashMap.set(shared, cursor, Option.zipWith(this.#position(cursor), Option.fromUndefinedOr(characters), Number.sum));
        });
        return characters === 0 ? this : this.with({ positions });
    }

    // --- [FILES]

    #load(file: string, missing: Option.Option<string> = Option.none()): Effect.Effect<Option.Option<string>> {
        return Option.match(HashMap.get(this.files, file), { onNone: () => Effect.orElseSucceed(this.services.read(file), () => missing), onSome: Effect.succeed });
    }

    fetch(path: Field): Effect.Effect<Option.Option<string>> {
        return Option.match(Option.isNone(this.remote) ? path.text : Option.none(), { onNone: () => Effect.succeedNone, onSome: (file) => this.#load(file) });
    }

    #write(text: Option.Option<string>, { file, cursor, append }: Extract<Descriptor['outputs'][number], { readonly file: string }>): AnalysisContext {
        const prior = Option.flatten(HashMap.get(this.files, file));
        const start = Option.flatMap(Option.fromUndefinedOr(cursor), (id) => (append ? Option.map(prior, String.length) : this.#position(id)));
        const end = Option.zipWith(start, text, (offset, output) => offset + output.length);
        const next = Option.map(Option.all([prior, start, text]), ([contents, offset, output]) => contents.slice(0, offset).padEnd(offset, '\0') + output + contents.slice(offset + output.length));
        return this.with({ files: HashMap.set(this.files, file, next), positions: cursor === undefined ? this.positions : HashMap.set(this.positions, cursor, end) });
    }

    record({ arguments: args, inner, opaque }: Invocation, printed = Option.none<string>()): Effect.Effect<(context: AnalysisContext) => AnalysisContext> {
        const paths = (fields: readonly Field[]) => fields.flatMap((field) => (field.isPattern ? Array.filter(HashMap.keys(this.files), (path) => Option.contains(field.matches(path), true)) : Option.toArray(field.text)));
        const writes = paths(args.writes);
        const deletes = paths(args.deletes);
        const copy = Option.exists(args.input, ({ roles }) => roles.includes('copy'));
        const consumes = copy || Option.exists(args.input, ({ roles }) => roles.includes('command'));
        const outputs = (fd: string) => this.#descriptor(fd).outputs.filter((target) => 'file' in target);
        const stdout = outputs('1');
        const stderr = outputs('2');
        const captured = writes.length + deletes.length + stdout.length + stderr.length > 0;
        return Option.isSome(this.remote) || (!consumes && !captured)
            ? Effect.succeed(Function.identity)
            : Effect.map(consumes ? this.read() : Effect.succeedNone, (inputText) => {
                  const contents = copy && args.flags.length === 0 ? inputText : Option.none<string>();
                  const text = Option.orElse(printed, () => (inner.length > 0 || (!opaque && args.sources.length > 0) ? Option.some('') : contents));
                  const destinations = Option.isNone(text) ? [...stdout, ...stderr] : stdout;
                  return (context: AnalysisContext) => {
                      const files = HashMap.setMany(context.files, [...Array.cartesian(writes, [contents]), ...Array.cartesian(deletes, [Option.none<string>()])]);
                      const written = (consumes ? context.consume('0', Option.getOrUndefined(inputText)?.length) : context).with({ files });
                      const possible = stdoutAndStderr.reduce((after, fd) => (after.#descriptor(fd).aliases === undefined || (fd === '2' && Option.isSome(text)) ? after : after.consume(fd, undefined)), written);
                      return Option.contains(text, '') ? written : destinations.reduce((current, target) => current.#write(text, target), possible);
                  };
              });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const descriptorNumber = String.replace(/^0+(?=\d)/v, '');
const handles = ({ cursor, aliases = [], outputs }: Descriptor) => [...aliases, ...Array.fromNullishOr(cursor), ...outputs.flatMap((item) => ('file' in item ? Array.fromNullishOr(item.cursor) : []))];
const merge = <K, V>(left: HashMap.HashMap<K, V>, right: HashMap.HashMap<K, V>, differ: (a: V | undefined, b: V | undefined) => V) =>
    left === right
        ? left
        : new Set([...HashMap.keys(left), ...HashMap.keys(right)]).values().reduce((all, key) => {
              const first = Option.getOrUndefined(HashMap.get(left, key));
              const second = Option.getOrUndefined(HashMap.get(right, key));
              const joined = Equal.equals(first, second) ? first : differ(first, second);
              return joined === undefined || Equal.equals(first, joined) ? all : HashMap.set(all, key, joined);
          }, left);

// --- [EXPORTS] -------------------------------------------------------------------------

export { AnalysisContext };
