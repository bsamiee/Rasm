import { Array, Data, Equal, HashMap, HashSet, Option } from 'effect';
import type { Stmt } from 'sh-syntax';
import { Binding } from '#/evaluation/binding';
import type { Origin } from '#/evaluation/origin';
import { Scope } from '#/evaluation/scope';
import type { Dialect } from '#/syntax/dialect';
import type { Script } from '#/syntax/script';

// --- [CONSTANTS] -----------------------------------------------------------------------

const status = '?';
const maxSplit = 64;
const maxListed = 16;

// --- [MODELS] --------------------------------------------------------------------------

class Variable extends Data.Class<{ readonly values: HashSet.HashSet<Binding>; readonly exported: boolean }> {
    static of(values: HashSet.HashSet<Binding>, exported: boolean): Variable {
        const held = new Variable({ values, exported });
        return HashSet.some(values, Binding.$is('Unknown')) ? new Variable({ values: HashSet.make(Binding.Unknown({ origins: held.origins })), exported }) : held;
    }

    get origins(): HashSet.HashSet<Origin> {
        return HashSet.reduce(this.values, HashSet.empty<Origin>(), (origins, binding) => HashSet.union(origins, Binding.origins(binding)));
    }

    get binding(): Binding {
        const [first] = this.values;
        return HashSet.size(this.values) === 1 && first !== undefined ? first : Binding.Unknown({ origins: this.origins });
    }

    join(that: Variable): Variable {
        return Variable.of(HashSet.union(this.values, that.values), this.exported || that.exported);
    }
}

class Total<A> extends Data.Class<{ readonly listed: HashMap.HashMap<string, A>; readonly unlisted: A }> {
    static of<A>(unlisted: A): Total<A> {
        return new Total({ listed: HashMap.empty(), unlisted });
    }

    get(name: string): A {
        return Option.getOrElse(HashMap.get(this.listed, name), () => this.unlisted);
    }

    set(name: string, value: A): Total<A> {
        return new Total({ listed: HashMap.set(this.listed, name, value), unlisted: this.unlisted });
    }

    join(that: Total<A>, joined: (self: A, that: A) => A): Total<A> {
        return new Total({ listed: HashMap.map(HashMap.union(this.listed, that.listed), (_, name) => joined(this.get(name), that.get(name))), unlisted: joined(this.unlisted, that.unlisted) });
    }
}

class State extends Data.Class<{
    readonly variables: Total<Variable>;
    readonly functions: Total<HashSet.HashSet<Option.Option<{ readonly body: Stmt; readonly script: Script }>>>;
    readonly positional: Option.Option<readonly Binding[]>;
    readonly name: string;
}> {
    // --- [CONSTRUCTION]

    static start(scope: Scope, dialect: Dialect): State {
        return new State({
            variables: new Total({ listed: HashMap.map(scope.variables, (binding, name) => Variable.of(HashSet.make(binding), Object.hasOwn(dialect.environment, name))), unlisted: Variable.of(HashSet.make(scope.unlisted), false) }),
            functions: Total.of(HashSet.make(Option.none<{ readonly body: Stmt; readonly script: Script }>())),
            positional: scope.positional,
            name: scope.name,
        });
    }

    // --- [READING]

    project(substitutions: Scope['substitutions'] = HashMap.empty()): Scope {
        return new Scope({ variables: HashMap.map(this.variables.listed, (held) => held.binding), unlisted: this.variables.unlisted.binding, positional: this.positional, name: this.name, substitutions });
    }

    split(names: Iterable<string>, substitutions?: Scope['substitutions']): readonly Scope[] {
        const several = Array.dedupe(Array.fromIterable(names)).flatMap((name) =>
            Option.match(HashMap.get(this.variables.listed, name), {
                onNone: () => [],
                onSome: ({ values }) => (HashSet.size(values) > 1 ? [{ name, values: Array.fromIterable(values) }] : []),
            }),
        );
        return several.reduce<readonly Scope[]>((scopes, { name, values }) => (scopes.length * values.length <= maxSplit ? Array.cartesianWith(scopes, values, (scope, binding) => scope.set(name, binding)) : scopes), [this.project(substitutions)]);
    }

    // --- [CHANGING]

    assign(name: string, values: HashSet.HashSet<Binding>, exported = this.variables.get(name).exported): State {
        return new State({ ...this, variables: this.variables.set(name, Variable.of(values, name !== status && exported)) });
    }

    bind(name: string, binding: Binding): State {
        return this.assign(name, HashSet.make(binding));
    }

    absorb(before: Scope, after: Scope): State {
        return HashMap.reduce(after.variables, this as State, (state, binding, name) => (Equal.equals(Option.some(binding), HashMap.get(before.variables, name)) ? state : state.bind(name, binding)));
    }

    define(names: readonly string[], body: Stmt, script: Script): State {
        const callee = HashSet.make(Option.some({ body, script }));
        return new State({ ...this, functions: names.reduce((functions, name) => functions.set(name, callee), this.functions) });
    }

    position(positional: State['positional']): State {
        return new State({ ...this, positional });
    }

    restore(to: State, locals: Iterable<string>): State {
        return new State({ ...this, positional: to.positional, variables: Array.fromIterable(locals).reduce((variables, local) => variables.set(local, to.variables.get(local)), this.variables) });
    }

    enter(scope: Scope, dialect: Dialect, positional: State['positional'], name: string): State {
        const started = State.start(scope, dialect);
        const passed = HashMap.filter(this.variables.listed, (held, key) => key !== status && (held.exported || key === 'PWD'));
        const base = this.variables.unlisted.exported ? Total.of(this.variables.unlisted) : started.variables;
        return new State({ ...started, variables: new Total({ listed: HashMap.union(base.listed, passed), unlisted: base.unlisted }), positional, name });
    }

    havoc(): State {
        return new State({
            variables: Total.of(Variable.of(HashSet.make(Binding.Unknown({ origins: HashSet.empty() })), true)),
            functions: new Total({ listed: HashMap.map(this.functions.listed, HashSet.add(Option.none<{ readonly body: Stmt; readonly script: Script }>())), unlisted: HashSet.make(Option.none<{ readonly body: Stmt; readonly script: Script }>()) }),
            positional: Option.none(),
            name: this.name,
        });
    }

    // --- [JOINING]

    join(that: State): State {
        return new State({
            variables: this.variables.join(that.variables, (held, other) => held.join(other)),
            functions: this.functions.join(that.functions, HashSet.union),
            positional: Option.filter(this.positional, () => Equal.equals(this.positional, that.positional)),
            name: this.name,
        });
    }

    widen(next: State, thresholds: ReadonlySet<string>): State {
        const finite = Binding.$match({
            Unset: () => true,
            Unknown: () => false,
            Known: ({ value }) => thresholds.has(value),
            Listed: ({ items }) => items.length <= maxListed && items.every((item) => thresholds.has(item)),
        });
        const settled = (held: Variable, name: string) => {
            const prior = this.variables.get(name);
            return name === status || Equal.equals(held.values, prior.values) || HashSet.every(HashSet.difference(held.values, prior.values), finite);
        };
        const functions = new Total({
            ...next.functions,
            listed: HashMap.map(next.functions.listed, (callees, name) => widenFunctions(this.functions.get(name), callees)),
        });
        return new State({
            ...next,
            variables: new Total({ ...next.variables, listed: HashMap.map(next.variables.listed, (held, name) => (settled(held, name) ? held : Variable.of(HashSet.make(Binding.Unknown({ origins: flatten(held.origins) })), held.exported))) }),
            functions,
            positional: Option.filter(next.positional, () => Equal.equals(next.positional, this.positional)),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const flatten = (origins: HashSet.HashSet<Origin>): HashSet.HashSet<Origin> => HashSet.reduce(origins, HashSet.empty<Origin>(), (flat, origin) => (origin._tag === 'Variable' ? HashSet.union(flat, flatten(origin.origins)) : HashSet.add(flat, origin)));
const functionKey = ({ body, script }: { readonly body: Stmt; readonly script: Script }) => `${script.source}\0${body.start}:${body.end}`;
const widenFunctions = (prior: HashSet.HashSet<Option.Option<{ readonly body: Stmt; readonly script: Script }>>, next: HashSet.HashSet<Option.Option<{ readonly body: Stmt; readonly script: Script }>>) => {
    const seen = new Set(prior.pipe(Array.fromIterable, Array.getSomes).map(functionKey));
    return HashSet.reduce(next, prior, (kept, callee) =>
        Option.match(callee, {
            onNone: () => HashSet.add(kept, callee),
            onSome: (defined) => (seen.has(functionKey(defined)) ? kept : HashSet.add(kept, callee)),
        }),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { State };
