import { Array, Data, Equal, Match, Option } from 'effect';
import type { Stmt, Word } from 'sh-syntax';
import type { Arguments } from '#/analysis/arguments';
import type { Field } from '#/evaluation/field';
import type { Origin } from '#/evaluation/origin';

// --- [TYPES] ---------------------------------------------------------------------------

type CommandWord = Arguments['subcommands'][number];
type RedirectionMode = 'read' | 'write' | 'append' | 'print' | 'feed' | 'duplicate';
type Place = Data.TaggedEnum<{ Local: { readonly cwd: Field }; Remote: { readonly host: Field } }>;
type Program = Data.TaggedEnum<{ Builtin: { readonly name: string }; Function: { readonly name: string }; External: { readonly name: string }; Unknown: { readonly origin: Origin } }>;
type Within = Data.TaggedEnum<{ Function: { readonly name: string }; Substitution: object; Subshell: object; Eval: object; Wrapper: { readonly name: string }; File: { readonly path: string } }>;
type Stdin = Data.TaggedEnum<{ Inherited: object; Piped: { readonly pipeline: number; readonly index: number }; File: { readonly path: Field }; Text: { readonly text: Option.Option<string> }; Closed: object }>;

// --- [MODELS] --------------------------------------------------------------------------

class Invocation extends Data.Class<{
    readonly program: Program;
    readonly source: string;
    readonly start: number;
    readonly end: number;
    readonly words: readonly CommandWord[];
    readonly node: Option.Option<Stmt>;
    readonly assigns: readonly { readonly name: string; readonly value: CommandWord }[];
    readonly arguments: Arguments;
    readonly redirections: readonly {
        readonly modes: readonly RedirectionMode[];
        readonly descriptor: Option.Option<string>;
        readonly target: Option.Option<Field>;
        readonly text: Option.Option<string>;
    }[];
    readonly opaque: boolean;
    readonly inner: readonly Invocation[];
    readonly place: Place;
    readonly within: readonly Within[];
    readonly stage: Option.Option<{ readonly pipeline: number; readonly index: number; readonly count: number }>;
    readonly stdin: Stdin;
    readonly background: boolean;
    readonly repeated: Option.Option<{ readonly source: string; readonly start: number; readonly end: number; readonly condition: boolean }>;
}> {
    // --- [CASES]

    static readonly Place = Data.taggedEnum<Place>();
    static readonly Program = Data.taggedEnum<Program>();
    static readonly Within = Data.taggedEnum<Within>();
    static readonly Stdin = Data.taggedEnum<Stdin>();

    // --- [IDENTITY]

    get name(): Option.Option<string> {
        return this.program._tag === 'Unknown' ? Option.none() : Option.some(this.program.name);
    }

    get label(): string {
        return [...Option.toArray(this.name), ...this.path].join(' ');
    }

    get cwd(): Option.Option<string> {
        return Match.valueTags(this.place, { Local: ({ cwd }) => cwd.text, Remote: () => Option.none() });
    }

    get leaves(): readonly Invocation[] {
        return [this, ...this.inner.flatMap(({ leaves }) => leaves)];
    }

    runs(...names: readonly string[]): boolean {
        return Option.exists(this.name, (name) => names.includes(name));
    }

    // --- [WORDS]

    get head(): Option.Option<Word> {
        return Option.flatMap(Array.head(this.words), ({ node }) => node);
    }

    get span(): Option.Option<readonly [Word, Word]> {
        return Option.all([this.head, Option.flatMap(Array.last(this.words), ({ node }) => node)]);
    }

    get argv(): Option.Option<readonly string[]> {
        return Option.all(this.words.map(({ text }) => text));
    }

    // --- [ARGUMENTS]

    get usage(): Arguments['usage'] {
        return this.arguments.usage;
    }

    get subcommands(): Arguments['subcommands'] {
        return this.arguments.subcommands;
    }

    get path(): readonly string[] {
        return Array.getSomes(this.subcommands.map(({ text }) => text));
    }

    get flags(): Arguments['flags'] {
        return this.arguments.flags;
    }

    get operands(): Arguments['operands'] {
        return this.arguments.operands;
    }

    get rest(): Arguments['rest'] {
        return this.arguments.rest;
    }

    operand(at = 0): Option.Option<string> {
        return Option.flatMap(Array.get(this.operands, at), ({ word }) => word.text);
    }

    has(...spellings: readonly string[]): boolean {
        return this.flags.some((bound) => bound.spells(...spellings));
    }

    only(...spellings: readonly string[]): boolean {
        return this.flags.every((bound) => bound.spells(...spellings));
    }

    values(...spellings: readonly string[]): readonly CommandWord[] {
        return this.flags.filter((bound) => bound.spells(...spellings)).flatMap(({ values }) => values);
    }

    // --- [EFFECTS]

    get reads(): readonly Field[] {
        return [...this.arguments.effects.reads, ...this.redirections.flatMap((redirection) => (redirection.modes.includes('read') ? Option.toArray(redirection.target) : []))];
    }

    get writes(): readonly Field[] {
        return [...this.arguments.effects.writes, ...this.redirections.flatMap((redirection) => (redirection.modes.includes('write') ? Option.toArray(redirection.target) : []))];
    }

    get deletes(): readonly Field[] {
        return this.arguments.effects.deletes;
    }

    // --- [PIPELINE]

    feeds(that: Invocation): boolean {
        return this.source === that.source && Option.exists(this.stage, ({ pipeline, index }) => Equal.equals(that.stdin, Invocation.Stdin.Piped({ pipeline, index })));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Invocation };
