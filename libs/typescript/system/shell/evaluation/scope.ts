import { Array, Data, Equal, Equivalence, HashMap, HashSet, Option, Struct } from 'effect';
import type { Stmt } from 'sh-syntax';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import type { Dialect } from '#/syntax/dialect';
import type { Script } from '#/syntax/script';

// --- [VALUES] --------------------------------------------------------------------------

const MAX_ALTERNATIVES = 16;
const writable = Option.some(false);
const unwritable = Option.some(true);
const lists = new Set(['array', 'association']);

// --- [TYPES] ---------------------------------------------------------------------------

type Callee = Option.Option<{ readonly body: Stmt; readonly script: Script }>;

class Variable extends Data.Class<{ readonly values: readonly Parameter[]; readonly exported: boolean; readonly readonly: Option.Option<boolean> }> {
    static of(value: Parameter, exported = false, readonly = writable): Variable {
        return new Variable({ values: [value], exported, readonly });
    }

    write(value: Parameter, exported: boolean): Variable {
        const assignment = Variable.of(value, exported);
        return Option.match(this.readonly, { onNone: () => this.join(assignment), onSome: (isKept) => (isKept ? this.#with({ exported }) : assignment) });
    }

    mark(readonly: Variable['readonly']): Variable {
        return this.#with({ readonly });
    }

    read(): Parameter {
        const [first = Parameter.unset, ...others] = this.values;
        return others.length === 0
            ? first
            : Parameter.unknown(
                  this.values.flatMap(({ origins }) => Array.fromIterable(origins)),
                  this.values.some(({ list }) => list),
              );
    }

    join(that: Variable): Variable {
        const readonly = Equal.equals(this.readonly, that.readonly) ? this.readonly : Option.none();
        const union = this.#with({ values: include(this.values, that.values), exported: this.exported || that.exported, readonly });
        return union.values.every(({ items }) => Option.isSome(items)) ? union : this.#with({ ...union, values: [union.read()] });
    }

    widen(that: Variable, thresholds: ReadonlySet<string>): Variable {
        const union = this.join(that);
        const isBounded = Array.differenceWith(Equal.equals<Parameter, Parameter>)(union.values, this.values).every(({ items }) => Option.exists(items, (texts) => texts.length <= MAX_ALTERNATIVES && texts.every((item) => thresholds.has(item))));
        return isBounded ? union : this.#with({ ...union, values: [Parameter.unknown(flatten(union.read().origins))] });
    }

    #with({ values = this.values, exported = this.exported, readonly = this.readonly }: Partial<Pick<Variable, 'values' | 'exported' | 'readonly'>>): Variable {
        return exported === this.exported && Equal.equals(readonly, this.readonly) && Equal.equals(values, this.values) ? this : new Variable({ values, exported, readonly });
    }
}

class Table<A> extends Data.Class<{ readonly listed: HashMap.HashMap<string, A>; readonly unlisted: A }> {
    get(name: string): A {
        return Option.getOrElse(HashMap.get(this.listed, name), () => this.unlisted);
    }

    set(name: string, value: A): Table<A> {
        return new Table({ ...this, listed: HashMap.set(this.listed, name, value) });
    }

    join(that: Table<A>, merge: (own: A, other: A) => A): Table<A> {
        const add = (entries: Table<A>['listed'], _: A, name: string) => {
            const own = this.get(name);
            const other = that.get(name);
            return own === other ? entries : HashMap.set(entries, name, merge(own, other));
        };
        const listed = this.listed === that.listed ? this.listed : HashMap.reduce(that.listed, HashMap.reduce(this.listed, this.listed, add), add);
        const unlisted = merge(this.unlisted, that.unlisted);
        return listed === this.listed && unlisted === this.unlisted ? this : new Table({ listed, unlisted });
    }
}

class Scope extends Data.Class<{
    readonly dialects: Array.NonEmptyReadonlyArray<Dialect>;
    readonly variables: Table<Variable>;
    readonly functions: Table<readonly Callee[]>;
    readonly locals: Option.Option<Table<Variable>>;
    readonly positional: Option.Option<readonly Parameter[]>;
    readonly name: string;
    readonly status: Parameter;
    readonly errors: readonly { readonly origin: Origin; readonly certain: boolean }[];
}> {
    static readonly identifier = /^[A-Z_a-z]\w*$/v;
    static readonly assignment = /^[A-Z_a-z]\w*=/v;
    static readonly failed = Parameter.unknown([Origin.Failure()]);

    static start({ dialect, operands = [], pwd = Option.none() }: { readonly dialect: Dialect; readonly operands?: readonly string[]; readonly pwd?: Option.Option<string> }): Scope {
        const initialVariables = dialect.variables.entries().map(([name, { value, attributes }]) => [name, Variable.of(attributes.isDisjointFrom(lists) ? Parameter.from(value) : Parameter.unknown([], true), attributes.has('export'), attributes.has('readonly') ? unwritable : writable)] as const);
        return new Scope({
            dialects: [dialect],
            variables: new Table({ listed: HashMap.fromIterable([...initialVariables, ['PWD', Variable.of(Parameter.from(pwd), true)]]), unlisted: dialect.hasAllVariables ? Variable.of(Parameter.unset) : unknown }),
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

    isEnabled(option: keyof Dialect['options']): boolean {
        return this.dialects.every(({ options }) => options[option]);
    }

    get(name: string): Parameter {
        const place = () => Option.match(this.positional, { onNone: () => Parameter.unknown(), onSome: (parameters) => parameters[Number(name) - 1] ?? Parameter.unset });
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
        return this.status === Scope.failed ? Option.some(false) : Option.map(this.status.text, (code) => code === '0');
    }

    get texts(): readonly string[] {
        return HashMap.toValues(this.variables.listed).flatMap(({ values }) => values.flatMap(({ items }) => Option.getOrElse(items, () => [])));
    }

    split(names: Iterable<string>): readonly Scope[] {
        return new Set(names).values().reduce<readonly Scope[]>(
            (scopes, name) => {
                const { values } = this.variables.get(name);
                return values.length > 1 && scopes.length * values.length <= MAX_ALTERNATIVES ? Array.cartesianWith(scopes, values, (scope, value) => scope.set(name, value)) : scopes;
            },
            this.dialects.length === 1 ? [this] : this.dialects.map((dialect) => this.#with({ dialects: [dialect] })),
        );
    }

    // --- [WRITING]

    #with(change: Partial<Scope>): Scope {
        return Struct.keys(change).every((key) => change[key] === this[key]) ? this : new Scope({ ...this, ...change });
    }

    set(name: string, value: Parameter, exported = this.variables.get(name).exported): Scope {
        const resetValue = Option.isSome(value.items) ? new Parameter({ ...Parameter.unset, items: value.items, list: value.list }) : value;
        const newValue = Option.isNone(value.items) && mentions(value.origins, name) ? value.toUnknown({ origins: flatten(value.origins) }) : resetValue;
        return this.#with({ variables: this.variables.set(name, this.variables.get(name).write(newValue, exported)) });
    }

    owns(name: string): boolean {
        return Option.exists(this.locals, ({ listed }) => HashMap.has(listed, name));
    }

    localize(name: string): Scope {
        const outer = this.variables.get(name);
        const inner = this.dialect.isZsh ? outer.mark(writable) : outer;
        return this.owns(name) ? this : this.#with({ locals: Option.map(this.locals, (locals) => locals.set(name, outer)), variables: outer === inner ? this.variables : this.variables.set(name, inner) });
    }

    protect(name: string): Scope {
        return this.#with({ variables: this.variables.set(name, this.variables.get(name).mark(unwritable)) });
    }

    configure(changes: Parameters<Dialect['configure']>[0]): Scope {
        return changes.length === 0 ? this : this.#with({ dialects: Array.map(this.dialects, (dialect) => dialect.configure(changes)) });
    }

    withStatus(status: Parameter): Scope {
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

    withPositional(positional: Scope['positional']): Scope {
        return this.#with({ positional });
    }

    // --- [CALLING]

    call(positional: Scope['positional'], owned: readonly string[]): Scope {
        const locals = new Table({ listed: HashMap.empty<string, Variable>(), unlisted: unknown });
        return owned.reduce((scope, name) => scope.localize(name), this.#with({ positional, locals: Option.some(locals) }));
    }

    return({ positional, locals }: Scope): Scope {
        const saved = Option.match(this.locals, { onNone: () => [], onSome: ({ listed }) => HashMap.toEntries(listed) });
        return this.#with({ positional, locals, variables: saved.reduce((variables, [name, outer]) => variables.set(name, outer), this.variables) });
    }

    restore(names: readonly string[], { variables: before }: Scope): Scope {
        return this.#with({ variables: names.reduce((variables, name) => variables.set(name, before.get(name)), this.variables) });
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

    covers(that: Scope): boolean {
        return this.join(that) === this;
    }

    join(that: Scope, merge = (own: Variable, other: Variable): Variable => own.join(other)): Scope {
        const locals = Option.zipWith(this.locals, that.locals, (own, other) => own.join(other, merge));
        const ended = [this, that].every(({ succeeded }) => Option.contains(succeeded, false)) ? Scope.failed : undecided;
        const joinScopes = () => ({
            dialects: include(this.dialects, that.dialects),
            variables: this.variables.join(that.variables, merge),
            functions: this.functions.join(that.functions, include),
            locals: isSame(this.locals, locals) ? this.locals : locals,
            positional: Equal.equals(this.positional, that.positional) ? this.positional : Option.none(),
            status: Equal.equals(this.status, that.status) ? this.status : ended,
        });
        return this === that ? this : this.#with(joinScopes());
    }

    widen(that: Scope, thresholds: ReadonlySet<string>): Scope {
        return this.join(that, (own, other) => own.widen(other, thresholds));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSame = Option.makeEquivalence(Equivalence.strictEqual<Table<Variable>>());
const undecided = Parameter.unknown();
const unknown = Variable.of(undecided, true);
const include = <Own extends readonly unknown[]>(own: Own, other: Own) => Array.match(Array.differenceWith(Equal.equals)(other, own), { onEmpty: () => own, onNonEmpty: (added): Array.NonEmptyReadonlyArray<Own[number]> => Array.appendAll(own, added) });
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
