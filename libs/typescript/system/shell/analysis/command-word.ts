import { Data, Equal, Hash, Option } from 'effect';
import type { Word } from 'sh-syntax';
import type { Expansion } from '#/evaluation/expansion';
import { Field } from '#/evaluation/field';
import { Parameter } from '#/evaluation/parameter';
import { Scope } from '#/evaluation/scope';

// --- [TYPES] ---------------------------------------------------------------------------

class CommandWord extends Data.Class<{ readonly field: Field; readonly exact: boolean; readonly node: Option.Option<Word> }> {
    static of(text: string): CommandWord {
        return new CommandWord({ field: Field.known(text), exact: true, node: Option.none() });
    }

    static inexact(field: Field): CommandWord {
        return new CommandWord({ field, exact: false, node: Option.none() });
    }

    static fromExpansion({ fields, exact }: Expansion, node: Word): readonly CommandWord[] {
        const source = fields.length === 1 ? Option.some(node) : Option.none();
        return fields.map((field) => new CommandWord({ field, exact, node: source }));
    }

    static positional(words: readonly CommandWord[]): Scope['positional'] {
        return Option.all(words.values().map((word) => (word.exact ? Option.some(word.parameter) : Option.none<Parameter>())));
    }

    // --- [IDENTITY]

    [Hash.symbol](): number {
        return Hash.structureKeys(this, ['field', 'exact']);
    }

    [Equal.symbol](that: Equal.Equal): boolean {
        return that instanceof CommandWord && this.exact === that.exact && Equal.equals(this.field, that.field) && Option.getOrUndefined(this.node) === Option.getOrUndefined(that.node);
    }

    readonly text = this.exact ? this.field.text : Option.none<string>();

    get program(): Option.Option<string> {
        return Option.map(this.text, (path) => path.slice(path.lastIndexOf('/') + 1));
    }

    get parameter(): Parameter {
        return Option.match(this.text, { onNone: () => Parameter.unknown(this.field.origins), onSome: Parameter.of });
    }

    spells(...words: readonly string[]): boolean {
        return Option.exists(this.text, (text) => words.includes(text));
    }

    // --- [TRANSFORMING]

    drop(count: number): CommandWord {
        return new CommandWord({ field: this.field.drop(count), exact: this.exact, node: Option.none() });
    }

    withPrefix(prefix: string): CommandWord {
        return new CommandWord({ field: this.field.surround({ prefix }), exact: this.exact, node: Option.none() });
    }

    splitAssignment(): Option.Option<{ readonly name: string; readonly value: Option.Option<Parameter> }> {
        const { prefix } = this.field;
        const equals = prefix.indexOf('=');
        const name = equals === -1 ? this.text : Option.some(prefix.slice(0, equals));
        return Option.map(
            Option.filter(name, (candidate) => Scope.identifier.test(candidate)),
            (identifier) => ({ name: identifier, value: equals === -1 ? Option.none() : Option.some(this.drop(equals + 1).parameter) }),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CommandWord };
