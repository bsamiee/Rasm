import { Array, Data, Equal, Option } from 'effect';
import type { Node, Stmt, Word } from 'sh-syntax';
import type { Arguments, CommandWord } from '#/analysis/arguments';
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
    readonly redirections: readonly { readonly modes: readonly ('read' | 'write' | 'append' | 'print' | 'feed' | 'duplicate')[]; readonly descriptor: Option.Option<string>; readonly target: Option.Option<Field>; readonly text: Option.Option<string> }[];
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

    get name(): Option.Option<string> {
        return 'name' in this.program ? Option.some(this.program.name) : Option.none();
    }

    get path(): readonly string[] {
        return this.arguments.subcommands.flatMap(({ text }) => Option.toArray(text));
    }

    get label(): string {
        return [...Option.toArray(this.name), ...this.path].join(' ');
    }

    get cwd(): Option.Option<string> {
        return this.host._tag === 'Local' ? this.host.cwd.text : Option.none();
    }

    get leaves(): readonly Invocation[] {
        return [this, ...this.inner.flatMap(({ leaves }) => leaves)];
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

    operand(at = 0): Option.Option<string> {
        return Option.flatMap(Array.get(this.arguments.operands, at), ({ word }) => word.text);
    }

    // --- [FLAGS]

    has(...spellings: readonly string[]): boolean {
        return this.arguments.flags.some((bound) => bound.spells(...spellings));
    }

    only(...spellings: readonly string[]): boolean {
        return this.arguments.flags.every((bound) => bound.spells(...spellings));
    }

    values(...spellings: readonly string[]): readonly CommandWord[] {
        return this.arguments.flags.flatMap((bound) => (bound.spells(...spellings) ? bound.values : []));
    }

    // --- [EFFECTS]

    get reads(): readonly Field[] {
        return [...this.arguments.effects.reads, ...this.#targets('read')];
    }

    get writes(): readonly Field[] {
        return [...this.arguments.effects.writes, ...this.#targets('write')];
    }

    get deletes(): readonly Field[] {
        return this.arguments.effects.deletes;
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
