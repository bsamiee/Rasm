import { Array, Data, Equal, HashMap, HashSet, Option } from 'effect';
import type { Stmt } from 'sh-syntax';
import type { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import type { Dialect } from '#/syntax/dialect';
import type { Script } from '#/syntax/script';

// --- [VALUES] --------------------------------------------------------------------------

const MAX_ALTERNATIVES = 16;

// --- [TYPES] ---------------------------------------------------------------------------

type Callee = Option.Option<{ readonly body: Stmt; readonly script: Script }>;

class Variable extends Data.Class<{ readonly values: readonly Parameter[]; readonly exported: boolean }> {
    static of(values: readonly Parameter[], exported: boolean): Variable {
        return new Variable({ values: values.every(({ items }) => Option.isSome(items)) ? values : [merge(values)], exported });
    }

    join(that: Variable): Variable {
        return this === that ? this : Variable.of(Array.union(this.values, that.values), this.exported || that.exported);
    }
}

class Table<A> extends Data.Class<{ readonly listed: HashMap.HashMap<string, A>; readonly unlisted: A }> {
    get(name: string): A {
        return this.listed.pipe(
            HashMap.get(name),
            Option.getOrElse(() => this.unlisted),
        );
    }

    set(name: string, value: A): Table<A> {
        return new Table({ listed: HashMap.set(this.listed, name, value), unlisted: this.unlisted });
    }

    join(that: Table<A>, joined: (self: A, that: A) => A): Table<A> {
        return this === that
            ? this
            : new Table({
                  listed: this.listed.pipe(
                      HashMap.union(that.listed),
                      HashMap.map((_, name) => joined(this.get(name), that.get(name))),
                  ),
                  unlisted: joined(this.unlisted, that.unlisted),
              });
    }
}

class Scope extends Data.Class<{ readonly dialects: Array.NonEmptyReadonlyArray<Dialect>; readonly variables: Table<Variable>; readonly functions: Table<readonly Callee[]>; readonly positional: Option.Option<readonly Parameter[]>; readonly name: string; readonly status: Parameter }> {
    static readonly identifier = /^[A-Z_a-z]\w*$/v;
    static readonly assignment = /^[A-Z_a-z]\w*=/v;

    static start({ dialect, operands = [], pwd = Option.none() }: { readonly dialect: Dialect; readonly operands?: readonly string[]; readonly pwd?: Option.Option<string> }): Scope {
        const { binary, environment, variables } = dialect;
        const held = variables.entries().map(([name, { value, exported, list }]) => {
            const text = Option.filter(value, (found) => name === 'IFS' || environment[name] === found);
            return [name, new Variable({ values: [list ? Parameter.unknown([], true) : Parameter.from(text)], exported })] as const;
        });
        return new Scope({
            dialects: [dialect],
            variables: new Table({ listed: HashMap.fromIterable([...held, ['PWD', new Variable({ values: [Parameter.from(pwd)], exported: true })]]), unlisted: new Variable({ values: [Parameter.unset], exported: false }) }),
            functions: new Table<readonly Callee[]>({ listed: HashMap.empty(), unlisted: [Option.none()] }),
            positional: Option.some(operands.map(Parameter.of)),
            name: binary,
            status: Parameter.of('0'),
        });
    }

    // --- [READING]

    get dialect(): Dialect {
        return this.dialects[0];
    }

    holds(option: keyof Dialect['options']): boolean {
        return this.dialects.every(({ options }) => options[option]);
    }

    get(name: string): Parameter {
        const place = () => Option.match(this.positional, { onNone: () => Parameter.unknown(), onSome: (given) => given[Number(name) - 1] ?? Parameter.unset });
        const held = /^[1-9]\d*$/v.test(name) ? place : () => merge(this.variables.get(name).values);
        return (specials.get(name)?.(this) ?? held()).referTo(name);
    }

    get separators(): Option.Option<string> {
        const { items, list } = merge(this.variables.get('IFS').values);
        return list ? Option.none() : Option.map(items, ([held = ' \t\n']) => held);
    }

    split(names: Iterable<string>): readonly Scope[] {
        return Array.dedupe(names).reduce<readonly Scope[]>(
            (scopes, name) => {
                const { values } = this.variables.get(name);
                return values.length > 1 && scopes.length * values.length <= MAX_ALTERNATIVES ? Array.cartesianWith(scopes, values, (scope, value) => scope.set(name, value)) : scopes;
            },
            this.dialects.map((dialect) => new Scope({ ...this, dialects: [dialect] })),
        );
    }

    // --- [WRITING]

    set(name: string, value: Parameter, exported = this.variables.get(name).exported): Scope {
        const unknown = mentions(value.origins, name) ? value.toUnknown({ origins: flatten(value.origins) }) : value;
        const held = Option.isSome(value.items) ? new Parameter({ ...Parameter.unset, items: value.items, list: value.list }) : unknown;
        return new Scope({ ...this, variables: this.variables.set(name, new Variable({ values: [held], exported })) });
    }

    configure(changes: Parameters<Dialect['configure']>[0]): Scope {
        return changes.length === 0 ? this : new Scope({ ...this, dialects: Array.map(this.dialects, (dialect) => dialect.configure(changes)) });
    }

    exited(status: Parameter): Scope {
        return new Scope({ ...this, status });
    }

    define(names: readonly string[], body: Stmt, script: Script): Scope {
        const callees = [Option.some({ body: Equal.byReferenceUnsafe(body), script })];
        return new Scope({ ...this, functions: names.reduce((functions, name) => functions.set(name, callees), this.functions) });
    }

    position(positional: Scope['positional']): Scope {
        return new Scope({ ...this, positional });
    }

    restore(to: Scope, locals: readonly string[]): Scope {
        return new Scope({ ...this, positional: to.positional, variables: locals.reduce((variables, local) => variables.set(local, to.variables.get(local)), this.variables) });
    }

    enter(started: Scope, positional: Scope['positional'], name: string): Scope {
        const passed = HashMap.filter(this.variables.listed, ({ exported }) => exported);
        const { listed, unlisted } = this.variables.unlisted.exported ? new Table({ listed: HashMap.empty<string, Variable>(), unlisted: this.variables.unlisted }) : started.variables;
        return new Scope({ ...started, variables: new Table({ listed: HashMap.union(listed, passed), unlisted }), positional, name });
    }

    havoc(): Scope {
        return new Scope({ ...this, variables: new Table({ listed: HashMap.empty(), unlisted: new Variable({ values: [Parameter.unknown()], exported: true }) }), functions: new Table({ ...this.functions, listed: HashMap.map(this.functions.listed, Array.union([Option.none()])) }), positional: Option.none() });
    }

    // --- [JOINING]

    join(that: Scope): Scope {
        return this === that
            ? this
            : new Scope({
                  dialects: Array.union(this.dialects, that.dialects),
                  variables: this.variables.join(that.variables, (held, other) => held.join(other)),
                  functions: this.functions.join(that.functions, (held, other) => (held === other ? held : Array.union(held, other))),
                  positional: Equal.equals(this.positional, that.positional) ? this.positional : Option.none(),
                  name: this.name,
                  status: this.status === that.status ? this.status : Parameter.unknown(),
              });
    }

    widen(next: Scope, thresholds: ReadonlySet<string>): Scope {
        const isFinite = ({ items }: Parameter) => Option.exists(items, (held) => held.length <= 16 && held.every((item) => thresholds.has(item)));
        const listed = HashMap.map(next.variables.listed, (held, name) => (held.values.every(isFinite) || Array.difference(held.values, this.variables.get(name).values).every(isFinite) ? held : new Variable({ values: [Parameter.unknown(flatten(merge(held.values).origins))], exported: held.exported })));
        return new Scope({ ...next, variables: new Table({ listed, unlisted: next.variables.unlisted }), positional: Equal.equals(next.positional, this.positional) ? next.positional : Option.none() });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const merge = (values: readonly Parameter[]): Parameter => {
    const [first = Parameter.unset, ...others] = values;
    const origins = values.reduce((held, value) => HashSet.union(held, value.origins), HashSet.empty<Origin>());
    return others.length === 0
        ? first
        : Parameter.unknown(
              origins,
              values.some(({ list }) => list),
          );
};
const mentions = (origins: HashSet.HashSet<Origin>, name: string): boolean => HashSet.some(origins, (origin) => origin._tag === 'Variable' && (origin.name === name || mentions(origin.origins, name)));
const flatten = (origins: HashSet.HashSet<Origin>): HashSet.HashSet<Origin> => HashSet.reduce(origins, HashSet.empty<Origin>(), (flat, origin) => (origin._tag === 'Variable' ? HashSet.union(flat, flatten(origin.origins)) : HashSet.add(flat, origin)));
const listPositional = ({ positional }: Scope): Parameter => {
    const given = Option.getOrElse(positional, () => []);
    const texts = Option.flatMap(positional, (held) => Option.all(held.map(({ text }) => text)));
    return Option.match(texts, {
        onNone: () =>
            Parameter.unknown(
                given.flatMap(({ origins }) => Array.fromIterable(origins)),
                true,
            ),
        onSome: Parameter.listed,
    });
};
const specials: ReadonlyMap<string, (scope: Scope) => Parameter> = new Map([
    ['0', ({ name }: Scope) => Parameter.of(name)],
    ['#', ({ positional }: Scope) => Parameter.from(Option.map(positional, ({ length }) => `${length}`))],
    ['?', ({ status }: Scope) => status],
    ['$', () => Parameter.unknown()],
    ['-', () => Parameter.unknown()],
    ['@', listPositional],
    ['*', listPositional],
]);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scope };
