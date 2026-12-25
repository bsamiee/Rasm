import { Array, Cache, type Cause, Chunk, Data, Effect, Equal, HashMap, Number, Option, type Record, Ref, Result } from 'effect';
import type { ArithmExpr, Node, Stmt, Word } from 'sh-syntax';
import { Arguments } from '#/analysis/arguments';
import { Invocation } from '#/analysis/invocation';
import type { ShellError } from '#/errors';
import type { Expansion } from '#/evaluation/expansion';
import { Field } from '#/evaluation/field';
import type { Scope } from '#/evaluation/scope';
import type { Usage } from '#/programs/usage';
import type { Dialect } from '#/syntax/dialect';
import type { Script } from '#/syntax/script';

// --- [VALUES] --------------------------------------------------------------------------

const MAX_LOOPED_COMMANDS = 1024;

// --- [TYPES] ---------------------------------------------------------------------------

type Services = {
    readonly parse: (source: string, dialect: Dialect) => Effect.Effect<Script, ShellError>;
    readonly probe: (shell: string, environment: Record.ReadonlyRecord<string, string>) => Effect.Effect<Option.Option<Dialect>>;
    readonly read: (path: string) => Effect.Effect<Option.Option<string>, Cause.NoSuchElementError>;
    readonly directory: (path: string) => Effect.Effect<boolean>;
    readonly programs: (program: string) => Effect.Effect<Option.Option<Usage>, ShellError>;
};

class Context extends Data.Class<{
    readonly services: Services;
    readonly files: Ref.Ref<HashMap.HashMap<string, Option.Option<string>>>;
    readonly found: Ref.Ref<Chunk.Chunk<Invocation>>;
    readonly looped: Ref.Ref<number>;
    readonly script: Script;
    readonly remote: Option.Option<Field>;
    readonly opened: ReadonlySet<Script>;
    readonly aliased: ReadonlySet<string>;
    readonly calls: ReadonlySet<Stmt>;
    readonly programs: ReadonlyMap<Node, readonly string[]>;
    readonly guarded: boolean;
    readonly breakable: boolean;
    readonly called: boolean;
    readonly at: Pick<Invocation, 'contexts' | 'stage' | 'stdin' | 'background' | 'loop'>;
}> {
    static readonly start = Effect.fnUntraced(function* (script: Script, services: Services) {
        const [files, found, looped, parsed] = yield* Effect.all([
            Ref.make(HashMap.empty<string, Option.Option<string>>()),
            Ref.make(Chunk.empty<Invocation>()),
            Ref.make(0),
            Cache.make({ capacity: Infinity, lookup: ({ source, dialect }: { readonly source: string; readonly dialect: Dialect }) => services.parse(source, dialect) }),
        ]);
        const at = { contexts: [], stage: Option.none(), stdin: Invocation.Stdin.Inherited(), background: false, loop: Option.none() };
        return new Context({ services: { ...services, parse: (source, dialect) => Cache.get(parsed, { source, dialect }) }, files, found, looped, script, remote: Option.none(), opened: new Set([script]), aliased: new Set(), calls: new Set(), programs: new Map(), guarded: false, breakable: false, called: false, at });
    });

    // --- [SITUATION]

    with(change: Partial<Pick<Context, 'found' | 'script' | 'remote' | 'opened' | 'aliased' | 'calls' | 'programs' | 'guarded' | 'breakable' | 'called'>>): Context {
        return new Context({ ...this, ...change });
    }

    set(at: Partial<Context['at']>): Context {
        return new Context({ ...this, at: { ...this.at, ...at } });
    }

    enter(...frames: Invocation['contexts']): Context {
        return this.set({ contexts: [...frames, ...this.at.contexts] });
    }

    loop(clause: Node, condition: boolean): Context {
        return this.with({ breakable: true }).set({ loop: Option.some({ script: this.script, clause: Equal.byReferenceUnsafe(clause), condition }) });
    }

    open(source: Option.Option<string>, dialect: Option.Option<Dialect>, remote = this.remote): Effect.Effect<Option.Option<Context>> {
        const parsed = Option.match(Option.all([source, dialect]), { onNone: () => Effect.succeedNone, onSome: ([text, held]) => Effect.option(this.services.parse(text, held)) });
        return Effect.map(parsed, (script) =>
            script.pipe(
                Option.filter((held) => !this.opened.has(held)),
                Option.map((held) => this.with({ script: held, remote, opened: new Set([...this.opened, held]) })),
            ),
        );
    }

    // --- [INVOCATIONS]

    emit(...invocations: readonly Invocation[]): Effect.Effect<void> {
        return Ref.update(this.found, Chunk.appendAll(Chunk.fromIterable(invocations)));
    }

    capture<A, E>(work: (context: Context) => Effect.Effect<A, E>): Effect.Effect<readonly [A, readonly Invocation[]], E> {
        return Chunk.empty<Invocation>().pipe(
            Ref.make,
            Effect.flatMap((found) => Effect.zip(work(this.with({ found })), found.pipe(Ref.get, Effect.map(distinct)))),
        );
    }

    invoke(command: Pick<Invocation, 'stmt' | 'words' | 'assigns' | 'redirections'>, scope: Scope, program: Invocation['program'], usage: Option.Option<Usage> = Option.none()): Invocation {
        const cwd = this.cwd(scope);
        const args = Arguments.parse(usage, command.words, cwd);
        const opaque = Invocation.Program.$match(program, { Function: () => false, Builtin: () => args.opaque && Option.isSome(usage), External: () => args.opaque, Shell: () => false, Unknown: () => true });
        return new Invocation({ ...command, ...this.at, stmt: Equal.byReferenceUnsafe(command.stmt), script: this.script, program, arguments: args, opaque, inner: [], host: Option.match(this.remote, { onNone: () => Invocation.Host.Local({ cwd }), onSome: (name) => Invocation.Host.Remote({ name }) }) });
    }

    // --- [LOOPS]

    get isSpent(): Effect.Effect<boolean> {
        return this.looped.pipe(
            Ref.get,
            Effect.map((count) => count >= MAX_LOOPED_COMMANDS),
        );
    }

    alternatives(scope: Scope, names: readonly string[]): Effect.Effect<readonly Scope[]> {
        const scopes = scope.split(names);
        return Effect.as(Option.isNone(this.at.loop) ? Effect.void : Ref.update(this.looped, Number.sum(scopes.length)), scopes);
    }

    // --- [WORDS]

    cwd(scope: Scope): Field {
        const { text, origins } = scope.get('PWD');
        return Option.match(Option.isNone(this.remote) ? text : Option.none(), { onNone: () => Field.unknown(...origins), onSome: Field.known });
    }

    expand(words: readonly Word[], scope: Scope): readonly [Scope, readonly Expansion[]] {
        return Array.mapAccum(words, scope, (from, word) => {
            const expansion = this.script.expand(word, { scope: from, programs: this.programs });
            return [expansion.scope, expansion];
        });
    }

    calculate(expression: ArithmExpr | null, scope: Scope): readonly [Scope, Option.Option<bigint>, Option.Option<boolean>] {
        const [after, value] = this.script.calculate(expression, { scope, programs: this.programs });
        return [after, value.pipe(Result.getSuccess, Option.flatten), Result.match(value, { onFailure: () => Option.some(false), onSuccess: Option.map((held) => held !== 0n) })];
    }

    // --- [FILES]

    load(file: string, missing: Option.Option<string> = Option.none()): Effect.Effect<Option.Option<string>> {
        return this.files.pipe(
            Ref.get,
            Effect.flatMap((files) => files.pipe(HashMap.get(file), Option.match({ onNone: () => Effect.orElseSucceed(this.services.read(file), () => missing), onSome: Effect.succeed }))),
        );
    }

    store(file: string, written: Option.Option<string>, append: boolean): Effect.Effect<void> {
        return Effect.flatMap(append ? this.load(file, Option.some('')) : Effect.succeedSome(''), (held) =>
            Ref.update(
                this.files,
                HashMap.set(
                    file,
                    Option.zipWith(held, written, (prior, text) => `${prior}${text}`),
                ),
            ),
        );
    }

    fetch(path: Field, remote = this.remote): Effect.Effect<Option.Option<string>> {
        return Option.match(Option.isNone(remote) ? path.text : Option.none(), { onNone: () => Effect.succeedNone, onSome: (file) => this.load(file) });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const distinct = (found: Chunk.Chunk<Invocation>): readonly Invocation[] => {
    const invocations = Chunk.toReadonlyArray(found);
    const kept = new Set(
        Map.groupBy(invocations, ({ stmt }) => stmt)
            .values()
            .flatMap((repeated) => Array.dedupe(repeated)),
    );
    return invocations.filter((invocation) => kept.has(invocation));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Context };
