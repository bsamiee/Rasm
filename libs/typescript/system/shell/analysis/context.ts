import { Array, Cache, type Cause, Chunk, Data, Effect, Equal, Function, HashMap, Match, Number, Option, Predicate, type Record, Ref, String, Struct } from 'effect';
import { type Assign, BinCmdOperator, type CmdSubst, type Node, ProcOperator, type ProcSubst, type Redirect, RedirOperator, type Stmt, type Word } from 'sh-syntax';
import { Arguments } from '#/analysis/arguments';
import { CommandWord } from '#/analysis/command-word';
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
const output = { descriptors: ['1'], modes: ['write'] } as const;
const appendedOutput = { ...output, modes: ['write', 'append'] } as const;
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
    [RedirOperator.DplOut]: { ...output, modes: ['duplicate'] },
    [RedirOperator.RdrOut]: output,
    [RedirOperator.ClbOut]: output,
    [RedirOperator.AppOut]: appendedOutput,
    [RedirOperator.AppClob]: appendedOutput,
    [RedirOperator.RdrAll]: { ...output, descriptors: stdoutAndStderr },
    [RedirOperator.RdrAllClob]: { ...output, descriptors: stdoutAndStderr },
    [RedirOperator.AppAll]: { ...appendedOutput, descriptors: stdoutAndStderr },
    [RedirOperator.AppAllClob]: { ...appendedOutput, descriptors: stdoutAndStderr },
};

// --- [TYPES] ---------------------------------------------------------------------------

type Redirection = Invocation['redirections'][number];
type Descriptor = { readonly stdin: Invocation['stdin']; readonly outputs: readonly (string | Invocation['pipes'][number])[]; readonly offset?: Ref.Ref<Option.Option<number>> };
type Services = {
    readonly parse: (source: string, dialect: Dialect) => Effect.Effect<Script, ShellError>;
    readonly probe: (shell: string, environment: Record.ReadonlyRecord<string, string>) => Effect.Effect<Option.Option<Dialect>>;
    readonly read: (path: string) => Effect.Effect<Option.Option<string>, Cause.NoSuchElementError>;
    readonly directory: (path: string) => Effect.Effect<boolean>;
    readonly findUsage: (program: string) => Effect.Effect<Option.Option<Usage>, ShellError>;
    readonly maxLoopedCommands: number;
};

class AnalysisContext extends Data.Class<{
    readonly services: Services;
    readonly files: Ref.Ref<HashMap.HashMap<string, Option.Option<string>>>;
    readonly invocations: Ref.Ref<Chunk.Chunk<Invocation>>;
    readonly loopedCommands: Ref.Ref<number>;
    readonly script: Script;
    readonly remote: Option.Option<Field>;
    readonly openScripts: ReadonlySet<Script>;
    readonly expandedAliases: ReadonlySet<string>;
    readonly calls: ReadonlySet<Stmt>;
    readonly programs: ReadonlyMap<Node, readonly string[]>;
    readonly isErrexitIgnored: boolean;
    readonly loops: number;
    readonly isReturnAllowed: boolean;
    readonly placement: Pick<Invocation, 'contexts' | 'stage' | 'background' | 'loop'>;
    readonly descriptors: HashMap.HashMap<string, Descriptor>;
    readonly pipeStderr: boolean;
}> {
    static readonly start = Effect.fnUntraced(function* (script: Script, services: Services) {
        const [files, invocations, loopedCommands, parsed] = yield* Effect.all([
            Ref.make(HashMap.empty<string, Option.Option<string>>()),
            Ref.make(Chunk.empty<Invocation>()),
            Ref.make(0),
            Cache.make({ capacity: Infinity, lookup: ({ source, dialect }: { readonly source: string; readonly dialect: Dialect }) => services.parse(source, dialect) }),
        ]);
        return new AnalysisContext({
            services: { ...services, parse: (source, dialect) => Cache.get(parsed, { source, dialect }) },
            files,
            invocations,
            loopedCommands,
            script,
            remote: Option.none(),
            openScripts: new Set([script]),
            expandedAliases: new Set(),
            calls: new Set(),
            programs: new Map(),
            isErrexitIgnored: false,
            loops: 0,
            isReturnAllowed: false,
            placement: { contexts: [], stage: Option.none(), background: false, loop: Option.none() },
            descriptors: HashMap.empty(),
            pipeStderr: false,
        });
    });

    // --- [EXECUTION]

    with(change: Partial<Pick<AnalysisContext, 'invocations' | 'script' | 'remote' | 'openScripts' | 'expandedAliases' | 'calls' | 'programs' | 'isErrexitIgnored' | 'loops' | 'isReturnAllowed' | 'descriptors' | 'pipeStderr' | 'placement'>>): AnalysisContext {
        return new AnalysisContext({ ...this, ...change });
    }

    set({ stdin, ...placement }: Partial<AnalysisContext['placement'] & Pick<Invocation, 'stdin'>>): AnalysisContext {
        const descriptors = stdin === undefined || stdin === this.stdinAt() ? this.descriptors : HashMap.set(this.descriptors, '0', { ...closed, stdin });
        return this.with({ descriptors, placement: { ...this.placement, ...placement } });
    }

    enter(...frames: Invocation['contexts']): AnalysisContext {
        return this.set({ contexts: [...frames, ...this.placement.contexts] });
    }

    substitute(body: CmdSubst | ProcSubst): AnalysisContext {
        const reads = body.type === 'ProcSubst' && body.op === ProcOperator.CmdOut;
        const descriptors = body.type === 'CmdSubst' && body.replyVar ? this.descriptors : HashMap.remove(this.descriptors, reads ? '0' : '1');
        return this.with({ descriptors, pipeStderr: false, placement: { ...this.placement, stage: Option.none(), contexts: [{ _tag: 'Substitution' }, ...this.placement.contexts] } });
    }

    pipeline(stage: Option.Option.Value<Invocation['stage']>, outgoing: BinCmdOperator | undefined): AnalysisContext {
        const { script } = this;
        const { pipeline, index } = stage;
        const stdin: Invocation['stdin'] = { _tag: 'Piped', script, pipeline, index: index - 1 };
        const connected = index === 0 ? this.descriptors : HashMap.set(this.descriptors, '0', { ...closed, stdin });
        const descriptors = outgoing === undefined ? connected : HashMap.set(connected, '1', { ...closed, outputs: [{ script, pipeline, index }] });
        return this.with({ descriptors, pipeStderr: outgoing === BinCmdOperator.PipeAll, placement: { ...this.placement, stage: Option.some(stage) } });
    }

    loop(clause: Node, condition: boolean): AnalysisContext {
        return this.with({ loops: this.loops + 1, isErrexitIgnored: this.isErrexitIgnored || condition }).set({ loop: Option.some({ script: this.script, clause: Equal.byReferenceUnsafe(clause), condition }) });
    }

    detach({ isBash }: Dialect): AnalysisContext {
        return this.with({ loops: isBash ? 0 : this.loops });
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

    invoke(command: Pick<Invocation, 'stmt' | 'words' | 'redirections'> & Partial<Pick<Invocation, 'assigns'>>, scope: Scope, program: Invocation['program'], usage: Option.Option<Usage> = Option.none()): Invocation {
        const { cwd } = scope;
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
            pipes: Array.dedupe(stdoutAndStderr.flatMap((fd) => this.#descriptor(fd).outputs.filter((target) => typeof target !== 'string'))),
            arguments: args,
            opaque,
            inner: [],
            host: Option.isSome(this.remote) ? { _tag: 'Remote', name: this.remote.value } : { _tag: 'Local', cwd },
        });
    }

    // --- [LOOPS]

    get isSpent(): Effect.Effect<boolean> {
        return Effect.map(Ref.get(this.loopedCommands), (count) => count >= this.services.maxLoopedCommands);
    }

    alternatives(scope: Scope, names: readonly string[]): Effect.Effect<readonly Scope[]> {
        const scopes = scope.split(names);
        return Effect.as(Option.isNone(this.placement.loop) ? Effect.void : Ref.update(this.loopedCommands, Number.sum(scopes.length)), scopes);
    }

    // --- [WORDS]

    expand(words: readonly Word[], scope: Scope): readonly [Scope, readonly Expansion[]] {
        return Array.mapAccum(words, scope, (from, word) => {
            const expansion = this.script.expand(word, { scope: from, programs: this.programs });
            return [expansion.scope, expansion];
        });
    }

    words(words: readonly Word[], scope: Scope): { readonly scope: Scope; readonly words: Invocation['words']; readonly isFailed: boolean } {
        const [after, expansions] = this.expand(words, scope);
        return { scope: after, words: Array.zipWith(expansions, words, CommandWord.fromExpansion).flat(), isFailed: expansions.some(({ failed }) => Option.isSome(failed)) };
    }

    calculate(node: Parameters<Script['calculate']>[0], scope: Scope): Expansion {
        return this.script.calculate(node, { scope, programs: this.programs });
    }

    assign({ name, value, array, index, append, naked }: Assign, scope: Scope) {
        const elements = array?.elems ?? [];
        const [after, expansions] = this.expand([...Array.fromNullishOr(value), ...elements.flatMap((element) => Array.fromNullishOr(element.value))], scope);
        const items = expansions.flatMap((expansion) => (expansion.exact ? expansion.fields.map((field) => Parameter.from(field.text, field.origins)) : [expansion.parameter.toUnknown()]));
        const collected = array === null ? (expansions[0]?.parameter ?? Parameter.of('')) : Parameter.collect(items);
        const parameter = elements.some((element) => element.index !== null) ? collected.toUnknown() : collected;
        const place = index === null ? Option.some(0n) : Option.map(this.calculate(index, scope).text, BigInt);
        const [word = CommandWord.of('')] = array === null && value !== null ? expansions.flatMap((expansion) => CommandWord.fromExpansion(expansion, value)) : [];
        return {
            scope: after,
            name: name?.value ?? '',
            naked,
            isFailed: expansions.some(({ failed }) => Option.isSome(failed)),
            word: array === null ? word : CommandWord.inexact(Field.unknown(...parameter.origins)),
            apply: (current: Parameter): Parameter => {
                const isKeyed = array !== null && current.list && Option.isNone(current.items);
                const newValue = isKeyed ? parameter.toUnknown() : parameter;
                const whole = append ? current.append(newValue) : newValue;
                const nextValue = index !== null || (array === null && current.list && !scope.dialect.isZsh) ? current.put(place, parameter, append, scope.dialect) : whole;
                return naked ? current : nextValue;
            },
        };
    }

    // --- [REDIRECTIONS]

    redirect(redirs: readonly Redirect[], scope: Scope): Effect.Effect<Pick<Invocation, 'redirections'> & { readonly scope: Scope; readonly context: AnalysisContext; readonly isFailed: boolean }> {
        const initial = { scope, opened: HashMap.empty<string, Descriptor>(), redirections: Chunk.empty<Redirection>(), isFailed: false };
        const multios = scope.isEnabled('multios');
        const apply = (state: typeof initial, op: RedirOperator, n: Redirect['n'], field: Field) => {
            const { opened, redirections } = state;
            const spelling = Option.getOrUndefined(field.text);
            const source = spelling !== undefined && operators[op].modes.includes('duplicate') ? duplication.exec(spelling)?.groups : undefined;
            const close = spelling === '-';
            const coprocess = spelling === 'p' && !scope.dialect.isBash;
            const file = op === RedirOperator.DplOut && n === null && spelling !== undefined && source === undefined && !close && !coprocess;
            const { descriptors, modes, feeds } = operators[file ? RedirOperator.RdrAll : op];
            const copy = modes.includes('duplicate');
            const target = copy || feeds !== undefined ? field : field.resolve(state.scope.cwd);
            const destinations = n === null ? descriptors : [descriptorNumber(n.value)];
            const text = feeds === undefined ? Option.none<string>() : Option.map(field.text, feeds);
            const redirect: Redirection = { descriptors: destinations, modes, target: Option.some(target), text };
            const from = source?.['descriptor'];
            const donor = from === undefined ? inherited : this.#descriptor(from, opened);
            const fails = copy && !close && (donor === closed || (from === undefined && spelling !== undefined && !coprocess));
            const read = modes.includes('read');
            const device = Option.contains(target.text, '/dev/null');
            const files = modes.includes('write') && !device ? Option.toArray(target.text) : [];
            const contents = read && device ? Option.some('') : text;
            const stdin: Invocation['stdin'] = read && !device ? { _tag: 'File', path: target } : closed.stdin;
            const supplied: Invocation['stdin'] = feeds !== undefined || Option.isSome(contents) ? { _tag: 'Text', text: contents } : stdin;
            return fails
                ? Effect.succeed({ ...state, isFailed: true })
                : Effect.gen({ self: this }, function* () {
                      const [path] = files;
                      yield* path !== undefined && Option.isNone(this.remote) ? this.#store(path, Option.some(''), read || modes.includes('append')) : Effect.void;
                      const duplicated = close ? closed : donor;
                      const channel = copy ? duplicated : yield* openedDescriptor(supplied, files);
                      const bindings = yield* Effect.reduce(
                          destinations,
                          () => opened,
                          (current, fd) => {
                              const prior = this.#descriptor(fd, current);
                              const combine = multios && channel !== closed && prior !== closed && (HashMap.has(current, fd) || prior.stdin._tag === 'Piped' || prior.outputs.some(Predicate.isObject));
                              return combine ? Effect.map(this.#combine(prior, channel), (value) => HashMap.set(current, fd, value)) : Effect.succeed(HashMap.set(current, fd, channel));
                          },
                      );
                      const moved = from !== undefined && source?.['move'] !== undefined ? HashMap.set(bindings, descriptorNumber(from), closed) : bindings;
                      return { ...state, opened: moved, redirections: Chunk.append(redirections, redirect) };
                  });
        };
        const expand = (state: typeof initial, { op, n, word, hdoc }: Redirect) => {
            const body = op === RedirOperator.Hdoc || op === RedirOperator.DashHdoc;
            const subject = body ? hdoc : word;
            const expansion = subject === null ? undefined : this.script.expand(subject, { scope: state.scope, programs: this.programs });
            const after = { ...state, scope: expansion?.scope ?? state.scope, isFailed: Option.isSome(expansion?.failed ?? Option.none()) };
            const fields = expansion?.fields ?? [body ? Field.known('') : Field.unknown(Origin.Unsupported())];
            return Effect.reduce(
                fields,
                () => after,
                (current, field) => (current.isFailed ? Effect.succeed(current) : apply(current, op, n, field)),
            );
        };
        const run = Effect.reduce(
            redirs,
            () => initial,
            (state, redirect) => (state.isFailed ? Effect.succeed(state) : expand(state, redirect)),
        );
        return redirs.length === 0 && !this.pipeStderr
            ? Effect.succeed({ context: this, scope, redirections: [], isFailed: false })
            : Effect.map(run, (state) => {
                  const opened = this.pipeStderr && !state.isFailed ? HashMap.set(state.opened, '2', this.#descriptor('1', state.opened)) : state.opened;
                  const context = this.with({ descriptors: HashMap.union(this.descriptors, opened), pipeStderr: false });
                  return { context, scope: state.scope, redirections: Chunk.toReadonlyArray(state.redirections), isFailed: state.isFailed };
              });
    }

    #descriptor(fd: string, opened?: AnalysisContext['descriptors']): Descriptor {
        const key = descriptorNumber(fd);
        const local = opened === undefined ? undefined : Option.getOrUndefined(HashMap.get(opened, key));
        return local ?? Option.getOrElse(HashMap.get(this.descriptors, key), () => inherited);
    }

    #combine(prior: Descriptor, next: Descriptor): Effect.Effect<Descriptor> {
        const outputs = [...prior.outputs, ...next.outputs];
        const combined = Effect.zipWith(this.read(prior), this.read(next), (left, right) => Option.zipWith(left, right, String.concat));
        return next.stdin._tag === 'Closed' ? Effect.succeed({ ...next, outputs }) : Effect.flatMap(combined, (text) => openedDescriptor({ _tag: 'Text', text }, outputs));
    }

    // --- [INPUT]

    stdinAt(fd = '0'): Invocation['stdin'] {
        return this.#descriptor(fd).stdin;
    }

    read(fd: string | Descriptor = '0'): Effect.Effect<Option.Option<string>> {
        const { stdin, offset } = Predicate.isString(fd) ? this.#descriptor(fd) : fd;
        const contents = stdin._tag === 'File' ? this.fetch(stdin.path) : Effect.succeed(stdin._tag === 'Text' ? stdin.text : Option.none<string>());
        return offset === undefined ? contents : Effect.zipWith(contents, Ref.get(offset), (text, start) => Option.zipWith(text, start, (value, index) => value.slice(index)));
    }

    readAll(fd = '0'): Effect.Effect<Option.Option<string>> {
        return Effect.tap(this.read(fd), (text) => this.consume(fd, Option.getOrUndefined(Option.map(text, String.length))));
    }

    consume(fd: string, characters: number | undefined): Effect.Effect<void> {
        const { offset } = this.#descriptor(fd);
        return offset === undefined ? Effect.void : Ref.update(offset, (position) => Option.zipWith(position, Option.fromUndefinedOr(characters), Number.sum));
    }

    // --- [FILES]

    #load(file: string, missing: Option.Option<string> = Option.none()): Effect.Effect<Option.Option<string>> {
        return Effect.flatMap(Ref.get(this.files), (files) => Option.match(HashMap.get(files, file), { onNone: () => Effect.orElseSucceed(this.services.read(file), () => missing), onSome: Effect.succeed }));
    }

    #store(file: string, contents: Option.Option<string>, append: boolean): Effect.Effect<void> {
        const prior = append ? this.#load(file, Option.some('')) : Effect.succeedSome('');
        return Effect.flatMap(prior, (current) => Ref.update(this.files, HashMap.set(file, Option.zipWith(current, contents, String.concat))));
    }

    fetch(path: Field): Effect.Effect<Option.Option<string>> {
        return Option.match(Option.isNone(this.remote) ? path.text : Option.none(), { onNone: () => Effect.succeedNone, onSome: (file) => this.#load(file) });
    }

    record({ arguments: args }: Invocation, printed: Option.Option<string> = Option.none()): Effect.Effect<void> {
        const writes = args.writes.flatMap(({ text }) => Option.toArray(text));
        const copy = args.flags.length === 0 && Option.exists(args.input, ({ roles }) => roles.includes('copy'));
        const stdout = this.#descriptor('1').outputs.filter(Predicate.isString);
        const stderr = this.#descriptor('2').outputs.filter(Predicate.isString);
        const captured = writes.length + stdout.length + stderr.length > 0;
        const copied = copy && captured ? this.readAll() : Effect.succeedNone;
        const ignored = copy && !captured ? this.consume('0', undefined) : Effect.void;
        return Option.isSome(this.remote) || !captured
            ? ignored
            : Effect.flatMap(copied, (contents) => {
                  const text = Option.orElse(printed, () => contents);
                  const destinations = Option.isNone(text) ? [...stdout, ...stderr] : stdout;
                  const files = Option.contains(text, '') ? [] : destinations;
                  return Effect.all([...writes.map((file) => this.#store(file, contents, false)), ...files.map((file) => this.#store(file, text, true))], { discard: true });
              });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const descriptorNumber = String.replace(/^0+(?=\d)/v, '');
const openedDescriptor = (stdin: Descriptor['stdin'], outputs: Descriptor['outputs']): Effect.Effect<Descriptor> => (stdin._tag === 'Closed' ? Effect.succeed({ stdin, outputs }) : Effect.map(Ref.make(Option.some(0)), (offset) => ({ stdin, outputs, offset })));

// --- [EXPORTS] -------------------------------------------------------------------------

export { AnalysisContext };
