import { Array, Data, Equal, Hash, Option, Struct } from 'effect';
import type { Node, Stmt, Word } from 'sh-syntax';
import { Arguments } from '#/analysis/arguments';
import type { CommandWord } from '#/analysis/command-word';
import type { Field } from '#/evaluation/field';
import type { Origin } from '#/evaluation/origin';
import type { Script } from '#/syntax/script';

// --- [TYPES] ---------------------------------------------------------------------------

type Pipe = { readonly script: Script; readonly pipeline: number; readonly index: number };

class Invocation extends Data.Class<{
    readonly script: Script;
    readonly stmt: Stmt;
    readonly program: Data.TaggedEnum<{ Builtin: { name: string }; Function: { name: string }; External: { name: string }; Shell: object; Unknown: { origin: Origin } }>;
    readonly words: readonly CommandWord[];
    readonly assigns: readonly { readonly name: string; readonly value: CommandWord }[];
    readonly arguments: Arguments;
    readonly redirections: readonly { readonly modes: readonly ('read' | 'write' | 'append' | 'here-document' | 'duplicate')[]; readonly descriptors: readonly string[]; readonly target: Option.Option<Field>; readonly text: Option.Option<string> }[];
    readonly opaque: boolean;
    readonly inner: readonly Invocation[];
    readonly host: Data.TaggedEnum<{ Local: { cwd: Field }; Remote: { name: Field } }>;
    readonly contexts: readonly Data.TaggedEnum<{ Function: { name: string }; Substitution: object; Subshell: object; Eval: object; Wrapper: { name: string }; File: { path: string } }>[];
    readonly stage: Option.Option<{ readonly pipeline: number; readonly index: number; readonly count: number }>;
    readonly stdin: Data.TaggedEnum<{ Inherited: object; Piped: Pipe; File: { path: Field }; Text: { text: Option.Option<string> }; Closed: object }>;
    readonly pipes: readonly Pipe[];
    readonly background: boolean;
    readonly loop: Option.Option<{ readonly script: Script; readonly clause: Node; readonly condition: boolean }>;
}> {
    [Hash.symbol](): number {
        return Hash.structureKeys(this, ['stmt', 'words']);
    }

    [Equal.symbol](that: Equal.Equal): boolean {
        return that instanceof Invocation && Struct.keys<Invocation>(this).every((key) => key === 'arguments' || Equal.equals(this[key], that[key]));
    }

    // --- [PROGRAM]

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
        return Option.all(this.words.values().map(({ text }) => text));
    }

    get args(): Option.Option<readonly string[]> {
        return Option.all(
            this.words
                .values()
                .drop(1)
                .map(({ text }) => text),
        );
    }

    operand(index = 0): Option.Option<string> {
        return Option.flatMap(Array.get(this.arguments.operands, index), ({ word }) => word.text);
    }

    // --- [FLAGS]

    hasFlag(...spellings: readonly string[]): boolean {
        return this.arguments.flags.some(Arguments.spells(...spellings));
    }

    hasOnlyFlags(...spellings: readonly string[]): boolean {
        return this.arguments.flags.every(Arguments.spells(...spellings));
    }

    flagValues(...spellings: readonly string[]): readonly CommandWord[] {
        return this.arguments.flags.filter(Arguments.spells(...spellings)).flatMap(Struct.get('values'));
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

    feeds({ stdin }: Invocation): boolean {
        return stdin._tag === 'Piped' && this.pipes.some(({ script, pipeline, index }) => script === stdin.script && pipeline === stdin.pipeline && index === stdin.index);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Invocation };
