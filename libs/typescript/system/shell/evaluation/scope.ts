import { Data, HashMap, HashSet, Iterable, Match, Option } from 'effect';
import type { Node } from 'sh-syntax';
import { Binding } from '#/evaluation/binding';
import type { Dialect } from '#/syntax/dialect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const unknown = Binding.Unknown({ origins: HashSet.empty() });

// --- [MODELS] --------------------------------------------------------------------------

class Scope extends Data.Class<{
    readonly variables: HashMap.HashMap<string, Binding>;
    readonly unlisted: Binding;
    readonly positional: Option.Option<readonly Binding[]>;
    readonly name: string;
    readonly substitutions: HashMap.HashMap<Node, readonly string[]>;
}> {
    // --- [READING]

    static readonly identifier = /^[A-Za-z_]\w*$/u;
    static readonly assignment = /^[A-Za-z_]\w*=/u;

    get(name: string): Binding {
        return Match.value(name).pipe(
            Match.when('0', () => Binding.Known({ value: this.name })),
            Match.when('#', () => Binding.from(Option.map(this.positional, (given) => `${given.length}`))),
            Match.when(Match.is('@', '*'), () =>
                Option.match(this.positional, {
                    onNone: () => unknown,
                    onSome: (given) =>
                        Option.match(Option.all(given.map(Binding.known)), {
                            onNone: () => Binding.Unknown({ origins: HashSet.fromIterable(Iterable.flatMap(given, Binding.origins)) }),
                            onSome: (items) => Binding.Listed({ items }),
                        }),
                }),
            ),
            Match.when(
                (held: string) => /^[1-9]\d*$/u.test(held),
                (place) => Option.match(this.positional, { onNone: () => unknown, onSome: (given) => given[Number(place) - 1] ?? Binding.Unset() }),
            ),
            Match.orElse(() => HashMap.get(this.variables, name).pipe(Option.getOrElse(() => this.unlisted))),
        );
    }

    text(name: string): Option.Option<string> {
        return Binding.known(this.get(name));
    }

    // --- [WRITING]

    set(name: string, held: Binding): Scope {
        return new Scope({ ...this, variables: HashMap.set(this.variables, name, held) });
    }

    // --- [CONSTRUCTION]

    static empty(dialect: Dialect): Scope {
        return new Scope({ variables: HashMap.empty(), unlisted: Binding.Unset(), positional: Option.some([]), name: dialect.binary, substitutions: HashMap.empty() });
    }

    static start(at: { readonly dialect: Dialect; readonly operands: readonly string[]; readonly pwd: Option.Option<string> }): Scope {
        const { binary, environment, variables } = at.dialect;
        const probed = variables.entries().map(([name, value]) => [name, Binding.from(Option.filter(value, (found) => name === 'IFS' || environment[name] === found))] as const);
        return new Scope({
            variables: HashMap.fromIterable([...probed, ['?', Binding.Known({ value: '0' })], ['$', unknown], ['-', unknown], ['PWD', Binding.from(at.pwd)]]),
            unlisted: Binding.Unset(),
            positional: Option.some(at.operands.map((value) => Binding.Known({ value }))),
            name: binary,
            substitutions: HashMap.empty(),
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scope };
