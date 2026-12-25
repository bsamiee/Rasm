import { Array, Data, Equal, Hash, Option, Struct } from 'effect';
import type { Node, Stmt, Word } from 'sh-syntax';
import type { Arguments } from '#/analysis/arguments';
import type { CommandWord } from '#/analysis/command-word';
import type { Field } from '#/evaluation/field';
import type { Origin } from '#/evaluation/origin';
import type { Script } from '#/syntax/script';

// --- [TYPES] ---------------------------------------------------------------------------

type Host = Data.TaggedEnum<{ Local: { readonly cwd: Field }; Remote: { readonly name: Field } }>;
type Program = Data.TaggedEnum<{ Builtin: { readonly name: string }; Function: { readonly name: string }; External: { readonly name: string }; Shell: object; Unknown: { readonly origin: Origin } }>;
type EvaluationContext = Data.TaggedEnum<{ Function: { readonly name: string }; Substitution: object; Subshell: object; Eval: object; Wrapper: { readonly name: string }; File: { readonly path: string } }>;
type Stdin = Data.TaggedEnum<{ Inherited: object; Piped: { readonly pipeline: number; readonly index: number }; File: { readonly path: Field }; Text: { readonly text: Option.Option<string> }; Closed: object }>;

class Invocation extends Data.Class<{
    readonly script: Script;
    readonly stmt: Stmt;
    readonly program: Program;
    readonly words: readonly CommandWord[];
    readonly assigns: readonly { readonly name: string; readonly value: CommandWord }[];
    readonly arguments: Arguments;
    readonly redirections: readonly { readonly modes: readonly ('read' | 'write' | 'append' | 'here-document' | 'duplicate')[]; readonly descriptors: readonly string[]; readonly target: Option.Option<Field>; readonly text: Option.Option<string> }[];
    readonly opaque: boolean;
    readonly inner: readonly Invocation[];
    readonly host: Host;
    readonly contexts: readonly EvaluationContext[];
    readonly stage: Option.Option<{ readonly pipeline: number; readonly index: number; readonly count: number }>;
    readonly stdin: Stdin;
    readonly background: boolean;
    readonly loop: Option.Option<{ readonly script: Script; readonly clause: Node; readonly condition: boolean }>;
}> {
    static readonly Host = Data.taggedEnum<Host>();
    static readonly Program = Data.taggedEnum<Program>();
    static readonly EvaluationContext = Data.taggedEnum<EvaluationContext>();
    static readonly Stdin = Data.taggedEnum<Stdin>();

    // --- [IDENTITY]

    [Hash.symbol](): number {
        return Hash.hash(this.words);
    }

    [Equal.symbol](that: Equal.Equal): boolean {
        return that instanceof Invocation && Struct.keys<Invocation>(this).every((key) => key === 'arguments' || Equal.equals(this[key], that[key]));
    }

    get name(): Option.Option<string> {
        return 'name' in this.program ? Option.some(this.program.name) : Option.none();
    }

    get subcommands(): readonly string[] {
        return this.arguments.subcommands.flatMap(({ text }) => Option.toArray(text));
    }

    get label(): string {
        return [...Option.toArray(this.name), ...this.subcommands].join(' ');
    }

    get cwd(): Option.Option<string> {
        return this.host._tag === 'Local' ? this.host.cwd.text : Option.none();
    }

    runs(...names: readonly string[]): boolean {
        return Option.exists(this.name, (name) => names.includes(name));
    }

    // --- [WORDS]

    get span(): Option.Option<readonly [Word, Word]> {
        return Option.all([Option.flatMap(Array.head(this.words), ({ node }) => node), Option.flatMap(Array.last(this.words), ({ node }) => node)]);
    }

    get argv(): Option.Option<readonly string[]> {
        return Option.all(this.words.map(({ text }) => text));
    }

    get args(): Option.Option<readonly string[]> {
        return Option.all(this.words.slice(1).map(({ text }) => text));
    }

    operand(index = 0): Option.Option<string> {
        return Option.flatMap(Array.get(this.arguments.operands, index), ({ word }) => word.text);
    }

    // --- [FLAGS]

    hasFlag(...spellings: readonly string[]): boolean {
        return this.arguments.flags.some((bound) => bound.spells(...spellings));
    }

    hasOnlyFlags(...spellings: readonly string[]): boolean {
        return this.arguments.flags.every((bound) => bound.spells(...spellings));
    }

    flagValues(...spellings: readonly string[]): readonly CommandWord[] {
        return this.arguments.flags.flatMap((bound) => (bound.spells(...spellings) ? bound.values : []));
    }

    // --- [EFFECTS]

    get reads(): readonly Field[] {
        return [...this.arguments.reads, ...this.#targets('read')];
    }

    get writes(): readonly Field[] {
        return [...this.arguments.writes, ...this.#targets('write')];
    }

    get deletes(): readonly Field[] {
        return this.arguments.deletes;
    }

    #targets(mode: 'read' | 'write'): readonly Field[] {
        return this.redirections.flatMap(({ modes, target }) => (modes.includes(mode) ? Option.toArray(target) : []));
    }

    feeds(that: Invocation): boolean {
        return this.script === that.script && Option.exists(this.stage, ({ pipeline, index }) => Equal.equals(that.stdin, Invocation.Stdin.Piped({ pipeline, index })));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Invocation };
