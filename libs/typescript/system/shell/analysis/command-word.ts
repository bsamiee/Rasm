import { Array, Data, Equal, Hash, Option } from 'effect';
import type { Word } from 'sh-syntax';
import type { Expansion } from '#/evaluation/expansion';
import { Field } from '#/evaluation/field';
import { Parameter } from '#/evaluation/parameter';
import type { Scope } from '#/evaluation/scope';

// --- [TYPES] ---------------------------------------------------------------------------

class CommandWord extends Data.Class<{ readonly field: Field; readonly exact: boolean; readonly node: Option.Option<Word> }> {
    static of(text: string): CommandWord {
        return new CommandWord({ field: Field.known(text), exact: true, node: Option.none() });
    }

    static inexact(field: Field): CommandWord {
        return new CommandWord({ field, exact: false, node: Option.none() });
    }

    static fromExpansion({ fields, exact }: Expansion, node: Word): readonly CommandWord[] {
        return fields.map((field) => new CommandWord({ field, exact, node: fields.length === 1 ? Option.some(Equal.byReferenceUnsafe(node)) : Option.none() }));
    }

    static positional(words: readonly CommandWord[]): Scope['positional'] {
        return words.every(({ exact }) => exact) ? Option.some(words.map(({ parameter }) => parameter)) : Option.none();
    }

    [Hash.symbol](): number {
        return Hash.hash(this.field);
    }

    [Equal.symbol](that: Equal.Equal): boolean {
        return that instanceof CommandWord && this.exact === that.exact && Equal.equals(this.field, that.field) && Equal.equals(this.node, that.node);
    }

    get text(): Option.Option<string> {
        return this.exact ? this.field.text : Option.none();
    }

    get program(): Option.Option<string> {
        return Option.map(this.text, (path) => path.slice(path.lastIndexOf('/') + 1));
    }

    get parameter(): Parameter {
        return Parameter.from(this.text, this.field.origins);
    }

    spells(...words: readonly string[]): boolean {
        return Option.exists(this.text, (text) => Array.contains(words, text));
    }

    after(prefix: string): CommandWord {
        return new CommandWord({ ...this, field: new Field({ ...this.field, pieces: [...Field.known(prefix).pieces, ...this.field.pieces] }), node: Option.none() });
    }

    split(): Option.Option<{ readonly name: string; readonly value: Option.Option<Parameter> }> {
        const { name, equals, value = '' } = /^(?<name>[A-Z_a-z]\w*)(?:(?<equals>=)(?<value>.*))?$/sv.exec(Option.getOrElse(this.text, () => this.field.prefix))?.groups ?? {};
        const isKnown = Option.isSome(this.text);
        const parameter = equals === undefined ? Option.none() : Option.some(isKnown ? Parameter.of(value) : Parameter.unknown(this.field.origins));
        return name === undefined || (equals === undefined && !isKnown) ? Option.none() : Option.some({ name, value: parameter });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CommandWord };
