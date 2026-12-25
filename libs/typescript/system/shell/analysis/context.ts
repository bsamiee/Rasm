import { Array, Cache, type Cause, Chunk, Data, Effect, Equal, Function, HashMap, Number, Option, type Record, Ref, String, Struct } from 'effect';
import { type Assign, type Node, type Redirect, RedirOperator, type Stmt, type Word } from 'sh-syntax';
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
const appendedOutput = { descriptors: ['1'], modes: ['write', 'append'] } as const;
const stdoutAndStderr = ['1', '2'] as const;
const redirections: Record<RedirOperator, Pick<Redirection, 'descriptors' | 'modes'> & { readonly feeds?: (text: string) => string }> = {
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
    readonly placement: Pick<Invocation, 'contexts' | 'stage' | 'stdin' | 'background' | 'loop'>;
}> {
    static readonly start = Effect.fnUntraced(function* (script: Script, services: Services) {
        const [files, invocations, loopedCommands, parsed] = yield* Effect.all([
            Ref.make(HashMap.empty<string, Option.Option<string>>()),
            Ref.make(Chunk.empty<Invocation>()),
            Ref.make(0),
            Cache.make({ capacity: Infinity, lookup: ({ source, dialect }: { readonly source: string; readonly dialect: Dialect }) => services.parse(source, dialect) }),
        ]);
        const placement = { contexts: [], stage: Option.none(), stdin: Invocation.Stdin.Inherited(), background: false, loop: Option.none() };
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
            placement,
        });
    });

    // --- [SITUATION]

    with(change: Partial<Pick<AnalysisContext, 'invocations' | 'script' | 'remote' | 'openScripts' | 'expandedAliases' | 'calls' | 'programs' | 'isErrexitIgnored' | 'loops' | 'isReturnAllowed'>>): AnalysisContext {
        return new AnalysisContext({ ...this, ...change });
    }

    set(placement: Partial<AnalysisContext['placement']>): AnalysisContext {
        return new AnalysisContext({ ...this, placement: { ...this.placement, ...placement } });
    }

    enter(...frames: Invocation['contexts']): AnalysisContext {
        return this.set({ contexts: [...frames, ...this.placement.contexts] });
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
        return Effect.flatMap(Ref.make(Chunk.empty<Invocation>()), (invocations) => Effect.zip(work(this.with({ invocations })), Effect.map(Ref.get(invocations), distinct)));
    }

    invoke(command: Pick<Invocation, 'stmt' | 'words' | 'redirections'> & Partial<Pick<Invocation, 'assigns'>>, scope: Scope, program: Invocation['program'], usage: Option.Option<Usage> = Option.none()): Invocation {
        const { cwd } = scope;
        const args = Arguments.parse(usage, command.words, cwd);
        const opaque = Invocation.Program.$match(program, { Function: () => false, Builtin: () => args.opaque && Option.isSome(Option.flatMap(usage, Struct.get('operands'))), External: () => args.opaque, Shell: () => false, Unknown: () => true });
        return new Invocation({
            assigns: [],
            ...command,
            ...this.placement,
            stmt: Equal.byReferenceUnsafe(command.stmt),
            script: this.script,
            program,
            arguments: args,
            opaque,
            inner: [],
            host: Option.match(this.remote, { onNone: () => Invocation.Host.Local({ cwd }), onSome: (name) => Invocation.Host.Remote({ name }) }),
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

    redirect(redirs: readonly Redirect[], scope: Scope): readonly Redirection[] {
        return redirs.map(({ op, n, word, hdoc }) => {
            const [, [expansion]] = this.expand(Array.fromNullishOr(hdoc ?? word), scope);
            const target = Option.map(Option.fromUndefinedOr(expansion), ({ fields: [field = Field.unknown(Origin.Unsupported())] }) => field);
            const isFile = op === RedirOperator.DplOut && n === null && Option.exists(Option.flatMap(target, Struct.get('text')), (text) => !/^(?:\d*-?|p)$/v.test(text));
            const { descriptors, modes, feeds } = redirections[isFile ? RedirOperator.RdrAll : op];
            const text = feeds === undefined ? Option.none() : Option.map(Option.flatMap(target, Struct.get('text')), feeds);
            return { modes, descriptors: n === null ? descriptors : [n.value], target: modes.includes('duplicate') ? target : Option.map(target, (field) => field.resolve(scope.cwd)), text };
        });
    }

    feed(redirects: readonly Redirection[]): AnalysisContext {
        const source = Array.findLast(redirects, ({ descriptors, modes }) => descriptors.includes('0') && modes.some((mode) => mode !== 'write' && mode !== 'append'));
        const { Text, Closed, File } = Invocation.Stdin;
        return Option.match(source, {
            onNone: () => this,
            onSome: ({ modes, target, text }) => {
                const isCopy = modes.includes('duplicate');
                const isClosed = Option.contains(Option.flatMap(target, Struct.get('text')), isCopy ? '-' : '/dev/null');
                const file = File({ path: Option.getOrElse(isCopy ? Option.none() : target, () => Field.unknown(Origin.Unsupported())) });
                const opened = isClosed ? Closed() : file;
                return this.set({ stdin: modes.includes('here-document') ? Text({ text }) : opened });
            },
        });
    }

    // --- [FILES]

    load(file: string, missing: Option.Option<string> = Option.none()): Effect.Effect<Option.Option<string>> {
        return Effect.flatMap(Ref.get(this.files), (files) => Option.match(HashMap.get(files, file), { onNone: () => Effect.orElseSucceed(this.services.read(file), () => missing), onSome: Effect.succeed }));
    }

    store(file: string, contents: Option.Option<string>, append: boolean): Effect.Effect<void> {
        const prior = append ? this.load(file, Option.some('')) : Effect.succeedSome('');
        return Effect.flatMap(prior, (current) =>
            Ref.update(
                this.files,
                HashMap.set(
                    file,
                    Option.zipWith(current, contents, (before, text) => `${before}${text}`),
                ),
            ),
        );
    }

    fetch(path: Field): Effect.Effect<Option.Option<string>> {
        return Option.match(Option.isNone(this.remote) ? path.text : Option.none(), { onNone: () => Effect.succeedNone, onSome: (file) => this.load(file) });
    }

    record({ redirections: redirects, stdin, arguments: args }: Invocation, printed: Option.Option<string> = Option.none()): Effect.Effect<void> {
        const isCopy = args.flags.length === 0 && Option.exists(args.input, ({ roles }) => roles.includes('copy'));
        const copied = isCopy && stdin._tag === 'Text' ? stdin.text : Option.none<string>();
        const redirected = redirects.flatMap(({ descriptors, modes, target }) => (modes.includes('write') ? Option.toArray(target).map((path) => ({ path, text: descriptors.includes('1') ? Option.orElse(printed, () => copied) : Option.none(), append: modes.includes('append') })) : []));
        const files = Option.isNone(this.remote) ? [...args.writes.map((path) => ({ path, text: copied, append: false })), ...redirected] : [];
        return Effect.forEach(files, ({ path, text, append }) => Option.match(path.text, { onNone: () => Effect.void, onSome: (file) => this.store(file, text, append) }), { discard: true });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const distinct = (chunk: Chunk.Chunk<Invocation>): readonly Invocation[] => {
    const invocations = Chunk.toReadonlyArray(chunk);
    const distinctInvocations = new Set(
        Map.groupBy(invocations, ({ stmt }) => stmt)
            .values()
            .flatMap((repeated) => Array.dedupe(repeated)),
    );
    return invocations.filter((invocation) => distinctInvocations.has(invocation));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { AnalysisContext };
