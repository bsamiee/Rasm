import { Array, Data, Equal, HashMap, HashSet, Option } from 'effect';
import type { Stmt } from 'sh-syntax';
import { Field } from '#/evaluation/field';
import type { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import type { Dialect } from '#/syntax/dialect';
import type { Script } from '#/syntax/script';

// --- [VALUES] --------------------------------------------------------------------------

const MAX_ALTERNATIVES = 16;
const lists = new Set(['array', 'association']);

// --- [TYPES] ---------------------------------------------------------------------------

type Callee = Option.Option<{ readonly body: Stmt; readonly script: Script }>;

class Variable extends Data.Class<{ readonly values: readonly Parameter[]; readonly exported: boolean }> {
    static of(value: Parameter, exported = false): Variable {
        return new Variable({ values: [value], exported });
    }

    read(): Parameter {
        const [first = Parameter.unset, ...others] = this.values;
        const origins = this.values.reduce((joined, value) => HashSet.union(joined, value.origins), HashSet.empty<Origin>());
        return others.length === 0
            ? first
            : Parameter.unknown(
                  origins,
                  this.values.some(({ list }) => list),
              );
    }

    join(that: Variable): Variable {
        const joined = new Variable({ values: Array.union(this.values, that.values), exported: this.exported || that.exported });
        return this === that || joined.values.every(({ items }) => Option.isSome(items)) ? joined : Variable.of(joined.read(), joined.exported);
    }
}

class Table<A> extends Data.Class<{ readonly listed: HashMap.HashMap<string, A>; readonly unlisted: A }> {
    get(name: string): A {
        return Option.getOrElse(HashMap.get(this.listed, name), () => this.unlisted);
    }

    set(name: string, value: A): Table<A> {
        return new Table({ ...this, listed: HashMap.set(this.listed, name, value) });
    }

    join(that: Table<A>, joined: (self: A, that: A) => A): Table<A> {
        const names = HashMap.union(this.listed, that.listed);
        return this === that ? this : new Table({ listed: HashMap.map(names, (_, name) => joined(this.get(name), that.get(name))), unlisted: joined(this.unlisted, that.unlisted) });
    }
}

class Scope extends Data.Class<{
    readonly dialects: Array.NonEmptyReadonlyArray<Dialect>;
    readonly variables: Table<Variable>;
    readonly functions: Table<readonly Callee[]>;
    readonly locals: Option.Option<HashMap.HashMap<string, Variable>>;
    readonly positional: Option.Option<readonly Parameter[]>;
    readonly name: string;
    readonly status: Parameter;
    readonly errors: readonly { readonly origin: Origin; readonly certain: boolean }[];
}> {
    static readonly identifier = /^[A-Z_a-z]\w*$/v;
    static readonly assignment = /^[A-Z_a-z]\w*=/v;

    static start({ dialect, operands = [], pwd = Option.none() }: { readonly dialect: Dialect; readonly operands?: readonly string[]; readonly pwd?: Option.Option<string> }): Scope {
        const stated = dialect.variables.entries().map(([name, { value, attributes }]) => [name, Variable.of(attributes.isDisjointFrom(lists) ? Parameter.from(value) : Parameter.unknown([], true), attributes.has('export'))] as const);
        return new Scope({
            dialects: [dialect],
            variables: new Table({ listed: HashMap.fromIterable([...stated, ['PWD', Variable.of(Parameter.from(pwd), true)]]), unlisted: dialect.complete ? Variable.of(Parameter.unset) : unknown }),
            functions: new Table<readonly Callee[]>({ listed: HashMap.empty(), unlisted: [Option.none()] }),
            locals: Option.none(),
            positional: Option.some(operands.map(Parameter.of)),
            name: dialect.binary,
            status: Parameter.of('0'),
            errors: [],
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
        const value = /^[1-9]\d*$/v.test(name) ? place() : (specials.get(name)?.(this) ?? this.variables.get(name).read());
        return value.referTo(name);
    }

    get separators(): Option.Option<string> {
        const { items, list } = this.variables.get('IFS').read();
        return list ? Option.none() : Option.map(items, ([separators = ' \t\n']) => separators);
    }

    get cwd(): Field {
        const { text, origins } = this.get('PWD');
        return Option.match(text, { onNone: () => Field.unknown(...origins), onSome: Field.known });
    }

    get succeeded(): Option.Option<boolean> {
        const isFailed = HashSet.some(this.status.origins, ({ _tag }) => _tag === 'Failure');
        return isFailed ? Option.some(false) : Option.map(this.status.text, (code) => code === '0');
    }

    get texts(): readonly string[] {
        return HashMap.toValues(this.variables.listed).flatMap(({ values }) => values.flatMap(({ items }) => Option.getOrElse(items, () => [])));
    }

    split(names: Iterable<string>): readonly Scope[] {
        return Array.dedupe(names).reduce<readonly Scope[]>(
            (scopes, name) => {
                const { values } = this.variables.get(name);
                return values.length > 1 && scopes.length * values.length <= MAX_ALTERNATIVES ? Array.cartesianWith(scopes, values, (scope, value) => scope.set(name, value)) : scopes;
            },
            this.dialects.map((dialect) => this.#with({ dialects: [dialect] })),
        );
    }

    // --- [WRITING]

    #with(change: Partial<Scope>): Scope {
        return new Scope({ ...this, ...change });
    }

    set(name: string, value: Parameter, exported = this.variables.get(name).exported): Scope {
        const settled = Option.isSome(value.items) ? new Parameter({ ...Parameter.unset, items: value.items, list: value.list }) : value;
        const written = Option.isNone(value.items) && mentions(value.origins, name) ? value.toUnknown({ origins: flatten(value.origins) }) : settled;
        return this.#with({ variables: this.variables.set(name, Variable.of(written, exported)) });
    }

    localize(name: string): Scope {
        return this.#with({ locals: Option.map(this.locals, (locals) => (HashMap.has(locals, name) ? locals : HashMap.set(locals, name, this.variables.get(name)))) });
    }

    configure(changes: Parameters<Dialect['configure']>[0]): Scope {
        return changes.length === 0 ? this : this.#with({ dialects: Array.map(this.dialects, (dialect) => dialect.configure(changes)) });
    }

    exited(status: Parameter): Scope {
        return this.#with({ status });
    }

    fail(origin: Origin, certain: boolean): Scope {
        return this.#with({ errors: [...this.errors, { origin, certain }] });
    }

    recover(): Scope {
        return this.errors.length === 0 ? this : this.#with({ errors: [] });
    }

    define(names: readonly string[], body: Stmt, script: Script): Scope {
        const callees = [Option.some({ body: Equal.byReferenceUnsafe(body), script })];
        return this.#with({ functions: names.reduce((functions, name) => functions.set(name, callees), this.functions) });
    }

    forget(names: readonly string[]): Scope {
        return this.#with({ functions: names.reduce((functions, name) => functions.set(name, [Option.none()]), this.functions) });
    }

    position(positional: Scope['positional']): Scope {
        return this.#with({ positional });
    }

    // --- [CALLING]

    call(positional: Scope['positional']): Scope {
        return this.#with({ positional, locals: Option.some(HashMap.empty()) });
    }

    return({ positional, locals }: Scope): Scope {
        const saved = Option.getOrElse(this.locals, () => HashMap.empty<string, Variable>());
        return this.#with({ positional, locals, variables: HashMap.reduce(saved, this.variables, (variables, outer, name) => variables.set(name, outer)) });
    }

    enter(started: Scope, positional: Scope['positional'], name: string): Scope {
        const own = HashMap.filter(started.variables.listed, ({ exported }) => !exported);
        const passed = HashMap.filter(this.variables.listed, ({ exported }) => exported);
        const { unlisted } = this.variables.unlisted.exported ? this.variables : started.variables;
        return new Scope({ ...started, variables: new Table({ listed: HashMap.union(own, passed), unlisted }), positional, name });
    }

    clear(value: Parameter): Scope {
        return this.#with({ variables: new Table({ listed: HashMap.filter(this.variables.listed, (_, name) => name === 'PWD'), unlisted: Variable.of(value, true) }) });
    }

    havoc(): Scope {
        return this.#with({ variables: new Table({ listed: HashMap.empty(), unlisted: unknown }), functions: new Table({ ...this.functions, listed: HashMap.map(this.functions.listed, Array.union([Option.none()])) }), positional: Option.none() });
    }

    // --- [JOINING]

    join(that: Scope): Scope {
        const locals = Option.zipWith(this.locals, that.locals, (own, other) => HashMap.map(HashMap.union(own, other), (_, name) => Option.match(Option.all([HashMap.get(own, name), HashMap.get(other, name)]), { onNone: () => unknown, onSome: ([left, right]) => left.join(right) })));
        return this === that
            ? this
            : this.#with({
                  dialects: Array.union(this.dialects, that.dialects),
                  variables: this.variables.join(that.variables, (own, other) => own.join(other)),
                  functions: this.functions.join(that.functions, (own, other) => (own === other ? own : Array.union(own, other))),
                  locals,
                  positional: Equal.equals(this.positional, that.positional) ? this.positional : Option.none(),
                  status: this.status === that.status ? this.status : Parameter.unknown(),
              });
    }

    widen(next: Scope, thresholds: ReadonlySet<string>): Scope {
        const isFinite = ({ items }: Parameter) => Option.exists(items, (known) => known.length <= MAX_ALTERNATIVES && known.every((item) => thresholds.has(item)));
        const listed = HashMap.map(next.variables.listed, (variable, name) => (Array.difference(variable.values, this.variables.get(name).values).every(isFinite) ? variable : Variable.of(Parameter.unknown(flatten(variable.read().origins)), variable.exported)));
        return next.#with({ variables: new Table({ ...next.variables, listed }), positional: Equal.equals(next.positional, this.positional) ? next.positional : Option.none() });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const unknown = Variable.of(Parameter.unknown(), true);
const mentions = (origins: HashSet.HashSet<Origin>, name: string): boolean => HashSet.some(origins, (origin) => origin._tag === 'Variable' && (origin.name === name || mentions(origin.origins, name)));
const flatten = (origins: HashSet.HashSet<Origin>): HashSet.HashSet<Origin> => HashSet.reduce(origins, HashSet.empty<Origin>(), (flat, origin) => (origin._tag === 'Variable' ? HashSet.union(flat, flatten(origin.origins)) : HashSet.add(flat, origin)));
const listPositional = ({ positional }: Scope): Parameter => Parameter.collect(Option.getOrElse(positional, () => [Parameter.unknown()]));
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
