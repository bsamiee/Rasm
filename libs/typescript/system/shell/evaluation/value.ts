import { Array, Data, HashMap, HashSet, Match, Option, Predicate } from 'effect';
import type { Node } from 'sh-syntax';
import type { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import type { Dialect } from '#/syntax/dialect';

// --- [TYPES] ---------------------------------------------------------------------------

type Role = Data.TaggedEnum<{ Argument: object; Assignment: object; Heredoc: { readonly expands: boolean }; Pattern: object; Operand: object; Redirect: object }>;
type Binding = Data.TaggedEnum<{ Unset: object; Known: { readonly value: string }; Listed: { readonly items: readonly string[] }; Unknown: { readonly origins: HashSet.HashSet<Origin> } }>;
type Expansion = Expanded | Refused;

// --- [CONSTANTS] -----------------------------------------------------------------------

const Role = Data.taggedEnum<Role>();
const Binding = Data.taggedEnum<Binding>();
const binding = (text: Option.Option<string>, origins: Iterable<Origin> = []): Binding => Option.match(text, { onNone: () => Binding.Unknown({ origins: HashSet.fromIterable(origins) }), onSome: (value) => Binding.Known({ value }) });
const known = (held: Binding): Option.Option<string> => Option.map(Option.liftPredicate(held, Binding.$is('Known')), ({ value }) => value);
const trace = (held: Binding): HashSet.HashSet<Origin> => (held._tag === 'Unknown' ? held.origins : HashSet.make(Origin.Literal()));

// --- [MODELS] --------------------------------------------------------------------------

class Expanded extends Data.TaggedClass('Expanded')<{ readonly fields: readonly Field[]; readonly exact: boolean; readonly refusals: readonly Origin[] }> {
    get text(): Option.Option<string> {
        return Option.flatMap(
            Option.filter(this.#only, () => this.exact),
            (field) => field.text,
        );
    }

    get binding(): Binding {
        return binding(this.text, [...this.fields.flatMap((field) => [...field.origins]), ...this.refusals]);
    }

    matches(candidate: string): Option.Option<boolean> {
        return Option.flatMap(this.#only, (field) => field.matches(candidate));
    }

    get #only(): Option.Option<Field> {
        return Option.map(Option.liftPredicate(this.fields, Predicate.isTupleOf(1)), Array.headNonEmpty);
    }
}

class Refused extends Data.TaggedClass('Refused')<{ readonly origin: Origin }> {
    get binding(): Binding {
        return binding(Option.none(), [this.origin]);
    }
}

class Scope extends Data.Class<{ readonly variables: HashMap.HashMap<string, Binding>; readonly unlisted: Binding; readonly positional: Option.Option<readonly Binding[]>; readonly name: string; readonly substitutions: HashMap.HashMap<Node, readonly string[]> }> {
    get(name: string): Binding {
        return Match.value(name).pipe(
            Match.when('0', () => Binding.Known({ value: this.name })),
            Match.when('#', () => binding(Option.map(this.positional, (given) => `${given.length}`))),
            Match.when(Match.is('@', '*'), () =>
                Option.match(
                    Option.flatMap(this.positional, (given) => Option.all(given.map(known))),
                    { onNone: () => Binding.Unknown({ origins: HashSet.fromIterable(Option.getOrElse(this.positional, Array.empty<Binding>).flatMap((held) => [...trace(held)])) }), onSome: (items) => Binding.Listed({ items }) },
                ),
            ),
            Match.when(
                (held: string) => /^[1-9]\d*$/u.test(held),
                (place) => Option.match(this.positional, { onNone: () => binding(Option.none()), onSome: (given) => given[Number(place) - 1] ?? Binding.Unset() }),
            ),
            Match.orElse(() => Option.getOrElse(HashMap.get(this.variables, name), () => this.unlisted)),
        );
    }

    text(name: string): Option.Option<string> {
        return known(this.get(name));
    }

    set(name: string, held: Binding): Scope {
        return new Scope({ ...this, variables: HashMap.set(this.variables, name, held) });
    }

    static start(at: { readonly dialect: Dialect; readonly operands: readonly string[]; readonly pwd: Option.Option<string> }): Scope {
        const { binary, environment, variables } = at.dialect;
        const probed = variables.entries().map(([name, value]) => [name, binding(Option.filter(value, (found) => name === 'IFS' || environment[name] === found))] as const);
        return new Scope({
            variables: HashMap.fromIterable([...probed, ['?', Binding.Known({ value: '0' })], ['$', binding(Option.none())], ['-', binding(Option.none())], ['PWD', binding(at.pwd)]]),
            unlisted: Binding.Unset(),
            positional: Option.some(at.operands.map((value) => Binding.Known({ value }))),
            name: binary,
            substitutions: HashMap.empty(),
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Binding, binding, Expanded, type Expansion, Refused, Role, Scope, trace };
