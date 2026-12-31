import { Array, Data, Equal, Hash, HashMap, HashSet, Option, Pipeable, Result, Struct } from 'effect';
import type { Stmt } from 'sh-syntax';
import type { Processor } from 'sh-syntax/sync';
import { calculate } from '#/evaluation/calculate';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import { Parameter } from '#/evaluation/parameter';
import type { Dialect } from '#/syntax/dialect';
import type { Script } from '#/syntax/script';

// --- [VALUES] --------------------------------------------------------------------------

const lists = new Set(['array', 'association']);
const undecided = Parameter.unknown();

// --- [TYPES] ---------------------------------------------------------------------------

type Callee = Option.Option<{ readonly body: Stmt; readonly script: Script }>;

type State = {
    readonly limits: { readonly maxAlternatives: number; readonly maxBraceWords: number; readonly maxLoopedCommands: number };
    readonly processor: Processor | undefined;
    readonly dialects: Array.NonEmptyReadonlyArray<Dialect>;
    readonly variables: HashMap.HashMap<string, Variable>;
    readonly subscripts?: readonly string[];
    readonly unlisted: Variable;
    readonly functions: HashMap.HashMap<string, readonly Callee[]>;
    readonly frames: readonly { readonly saved: HashMap.HashMap<string, Variable>; readonly options: Option.Option<Array.NonEmptyReadonlyArray<Dialect>> }[];
    readonly positional: Option.Option<readonly Parameter[]>;
    readonly name: string;
    readonly status: Parameter;
    readonly errors: readonly { readonly origin: Origin; readonly certain: boolean }[];
};

class Variable extends Data.Class<{ readonly values: readonly Parameter[]; readonly exported: boolean; readonly readonly: Option.Option<boolean>; readonly integer: Option.Option<boolean> }> {
    static readonly unset = Variable.of(Parameter.unset);
    static readonly unknown = Variable.of(undecided, true);

    static of(value: Parameter, exported = false, readonly = Option.some(false), integer = Option.some(false)): Variable {
        return new Variable({ values: [value], exported, readonly, integer });
    }

    read(): Parameter {
        return this.values.length === 1 ? (this.values[0] ?? Parameter.unset) : Parameter.unresolved(this.values);
    }

    write(value: Parameter, exported: boolean, readonly = this.readonly, integer = this.integer): Variable {
        const assignment = Variable.of(value, exported, readonly, integer);
        const kept = exported === this.exported ? this : new Variable({ ...this, exported });
        return Option.match(this.readonly, { onNone: () => kept.join(assignment), onSome: (protectedValue) => (protectedValue ? kept : assignment) });
    }

    join(that: Variable, bounded?: (items: readonly string[]) => boolean): Variable {
        const values = include(this.values, that.values);
        const readonly = Equal.equals(this.readonly, that.readonly) ? this.readonly : Option.none<boolean>();
        const integer = Equal.equals(this.integer, that.integer) ? this.integer : Option.none<boolean>();
        const exported = this.exported || that.exported;
        const combined = new Variable({ values, exported, readonly, integer });
        const widened = bounded !== undefined && values.slice(this.values.length).some(({ items }) => !Option.exists(items, bounded));
        const value = () => {
            const merged = combined.read();
            return Variable.of(widened ? merged.toUnknown({ origins: flatten(merged.origins) }) : merged, exported, readonly, integer);
        };
        const result = widened || (values.length > 1 && values.some(({ slots }) => Option.isNone(slots))) ? value() : combined;
        return Equal.equals(this, result) ? this : result;
    }
}

class Scope extends Pipeable.Class {
    static readonly identifier = /^[A-Z_a-z]\w*$/v;
    static readonly assignment = /^[A-Z_a-z]\w*=/v;
    static readonly failed = Parameter.unknown([Origin.Failure()]);

    static start({
        dialect,
        processor,
        operands = [],
        pwd = Option.none(),
        maxAlternatives = 16,
        maxBraceWords = 10_000,
        maxLoopedCommands = 1024,
    }: Partial<State['limits']> & { readonly dialect: Dialect; readonly processor?: Processor; readonly operands?: readonly string[]; readonly pwd?: Option.Option<string> }): Scope {
        const initial = dialect.variables.entries().map(([name, { value, attributes }]) => [name, Variable.of(attributes.isDisjointFrom(lists) ? Parameter.from(value) : Parameter.unknown([], true), attributes.has('export'), Option.some(attributes.has('readonly')), Option.some(attributes.has('integer')))] as const);
        return new Scope({
            limits: { maxAlternatives, maxBraceWords, maxLoopedCommands },
            processor,
            dialects: [dialect],
            variables: HashMap.fromIterable([...initial, ['PWD', Variable.of(Parameter.from(pwd), true)]]),
            unlisted: dialect.hasAllVariables ? Variable.unset : Variable.unknown,
            functions: HashMap.empty(),
            frames: [],
            positional: Option.some(operands.map(Parameter.of)),
            name: dialect.binary,
            status: Parameter.of('0'),
            errors: [],
        });
    }

    readonly #state: State;

    private constructor(state: State) {
        super();
        this.#state = state;
    }

    get limits() {
        return this.#state.limits;
    }

    get dialect() {
        return this.#state.dialects[0];
    }

    get positional() {
        return this.#state.positional;
    }

    get name() {
        return this.#state.name;
    }

    get status() {
        return this.#state.status;
    }

    get errors() {
        return this.#state.errors;
    }

    get hasFailed() {
        return this.errors.at(-1)?.certain === true;
    }

    get inFunction() {
        return this.#state.frames.length > 0;
    }

    get separators(): Option.Option<string> {
        const { items, list } = this.#variable('IFS').read();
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
        return HashMap.toValues(this.#state.variables).flatMap(({ values }) => values.flatMap(({ items }) => Option.getOrElse(items, () => [])));
    }

    #with(change: Partial<State>): Scope {
        return Struct.keys(change).every((key) => change[key] === this.#state[key]) ? this : new Scope({ ...this.#state, ...change });
    }

    #frames(index: number, change: (frame: State['frames'][number]) => State['frames'][number]) {
        return Option.getOrElse(Array.modify(this.#state.frames, index, change), () => this.#state.frames);
    }

    #variable(name: string, variables = this.#state.variables): Variable {
        return Option.getOrElse(HashMap.get(variables, name), () => this.#state.unlisted);
    }

    #integer(text: string): Option.Option<bigint> {
        const { processor } = this.#state;
        const parse = Option.liftThrowable((read: Processor) => read(`(( ${text} ))`, { variant: this.dialect.variant }).stmts);
        const parsed = processor === undefined || Scope.identifier.test(text) || /^[+\-]?\d[\w#@]*$/v.test(text) ? Option.none() : parse(processor);
        const command = Option.getOrUndefined(Option.filter(parsed, (statements) => statements.length === 1))?.[0]?.cmd;
        const expression = command?.type === 'ArithmCmd' ? command.x : text;
        const [after, value] = calculate(expression, this, { text: ({ parts: [part, ...rest] }, scope) => [scope, part?.type === 'Lit' && rest.length === 0 ? Option.some(part.value) : Option.none()], matches: (_, __, scope) => [scope, Option.none()] });
        return after === this ? Result.getSuccess(value) : Option.none();
    }

    // --- [IDENTITY]

    [Hash.symbol](): number {
        return Hash.hash(this.#state);
    }

    [Equal.symbol](that: Equal.Equal): boolean {
        return that instanceof Scope && Equal.equals(this.#state, that.#state);
    }

    // --- [PARAMETERS]

    get(name: string): Parameter {
        const place = () => Option.match(this.positional, { onNone: () => undecided, onSome: (parameters) => parameters[Number(name) - 1] ?? Parameter.unset });
        const value = /^[1-9]\d*$/v.test(name) ? place() : (specials.get(name)?.(this) ?? this.#variable(name).read());
        return value.referTo(name);
    }

    select(text: string, position?: Option.Option<bigint>) {
        const { name = text, index } = /^(?<name>[A-Z_a-z]\w*)\[(?<index>.+)\]$/sv.exec(text)?.groups ?? {};
        const base = this.get(name);
        const named = Scope.identifier.test(name);
        const first = base.list && named && this.dialect.options.ksharrays;
        const evaluate = (expression: string) => {
            const { subscripts = [] } = this.#state;
            return subscripts.includes(expression) ? Option.none<bigint>() : this.#with({ subscripts: [...subscripts, expression] }).#integer(expression);
        };
        const subscript = index === undefined ? position : evaluate(index);
        const slot = subscript ?? (first ? Option.some(0n) : undefined);
        const write = (scope: Scope, value: Parameter) => scope.set(name, slot === undefined ? value : scope.get(name).put(slot, value, false, scope.dialect));
        return { name, named, subscript, value: slot === undefined ? base : base.index(slot, this.dialect), write };
    }

    withPositional(positional: Scope['positional']): Scope {
        return this.#with({ positional });
    }

    // --- [VARIABLES]

    attributes(name: string): Pick<Variable, 'readonly' | 'exported' | 'integer'> {
        return Struct.pick(this.#variable(name), ['readonly', 'exported', 'integer']);
    }

    set(name: string, value: Parameter, exported?: boolean): Scope {
        const current = this.#variable(name);
        const next = current.write(this.#stored(name, value, current.integer), exported ?? (this.dialect.options.allexport || current.exported));
        return Option.contains(current.readonly, true) ? this : this.#with({ variables: HashMap.set(this.#state.variables, name, next) });
    }

    declare(
        name: string,
        declaration: {
            readonly visibility: 'local' | 'global' | 'visible';
            readonly inherit: boolean;
            readonly exported: boolean | undefined;
            readonly readonly: boolean | undefined;
            readonly integer?: boolean | undefined;
            readonly naked: boolean;
            readonly assign: (current: Parameter, integer: Variable['integer']) => Parameter;
        },
    ) {
        const { visibility, inherit, exported, readonly, integer, naked, assign } = declaration;
        const { variables, frames } = this.#state;
        const global = visibility === 'global' ? frames.findIndex(({ saved }) => HashMap.has(saved, name)) : -1;
        const frame = frames.at(-1);
        const local = visibility === 'local' && frame !== undefined && !HashMap.has(frame.saved, name);
        const outer = this.#variable(name, frames[global]?.saved);
        const shadow = local && (this.dialect.isZsh || (this.dialect.isBash && frames.some(({ saved }) => HashMap.has(saved, name))));
        const variable = shadow ? new Variable({ ...outer, readonly: Option.some(false) }) : outer;
        const resets = local && !inherit && (!this.dialect.isPosix || !naked);
        const empty = this.dialect.isZsh ? Parameter.of('') : Parameter.unset;
        const numeric = integer === undefined && !resets ? variable.integer : Option.some(integer === true);
        const value = assign(resets ? empty : variable.read(), numeric);
        const refuses = local || !naked || readonly === false;
        const allowed = refuses ? Option.map(variable.readonly, (locked) => !locked) : Option.some(true);
        const exportedValue = exported ?? (variable.exported || this.dialect.options.allexport);
        const next = variable.write(naked && this.dialect.isBash ? value : this.#stored(name, value, numeric), exportedValue, readonly === true ? Option.some(true) : variable.readonly, numeric);
        const index = local ? frames.length - 1 : global;
        const saved = this.#frames(index, (entry) => ({ ...entry, saved: HashMap.set(entry.saved, name, local ? outer : next) }));
        const scope = this.#with({ frames: saved, variables: global < 0 ? HashMap.set(variables, name, next) : variables });
        return { scope: Option.contains(allowed, false) ? this : scope, allowed };
    }

    unset(name: string): Scope {
        const { variables, frames } = this.#state;
        const current = this.#variable(name);
        const index = frames.findLastIndex(({ saved }) => HashMap.has(saved, name));
        const reveal = this.dialect.isBash && index !== -1 && index < frames.length - 1 && this.dialect.settings.get('localvar_unset') !== true;
        const removed = reveal ? this.#frames(index, ({ saved, options }) => ({ saved: HashMap.remove(saved, name), options })) : frames;
        const value = reveal ? this.#variable(name, frames[index]?.saved) : Variable.unset;
        const after = this.#with({ frames: removed, variables: HashMap.set(variables, name, value) });
        return Option.match(current.readonly, { onNone: () => this.join(after), onSome: (locked) => (locked ? this : after) });
    }

    invalidateVariables(value = undecided): Scope {
        const invalidate = (variable: Variable) => variable.write(value, variable.exported);
        const { variables, unlisted } = this.#state;
        return this.#with({ variables: HashMap.map(variables, invalidate), unlisted: invalidate(unlisted) });
    }

    #stored(name: string, input: Parameter, integer: Variable['integer']): Parameter {
        const value = Option.contains(integer, false) ? input : input.map((text) => Option.filter(Option.map(this.#integer(text), String), (number) => Option.isSome(integer) || number === text));
        const normalized = Option.isSome(value.slots) ? new Parameter({ ...Parameter.unset, slots: value.slots, list: value.list }) : value;
        return Option.isNone(value.slots) && mentions(value.origins, name) ? value.toUnknown({ origins: flatten(value.origins) }) : normalized;
    }

    // --- [OPTIONS]

    isEnabled(option: keyof Dialect['options']): boolean {
        return this.#state.dialects.every(({ options }) => options[option]);
    }

    configure(changes: Parameters<Dialect['configure']>[0]): Scope {
        return changes.length === 0 ? this : this.#with({ dialects: Array.map(this.#state.dialects, (dialect) => dialect.configure(changes)) });
    }

    localOptions(): Scope {
        const { frames } = this.#state;
        return this.#with({ frames: this.#frames(frames.length - 1, (frame) => ({ ...frame, options: Option.orElse(frame.options, () => Option.some(this.#state.dialects)) })) });
    }

    // --- [STATUS]

    withStatus(status: Parameter): Scope {
        return this.#with({ status });
    }

    fail(origin: Origin, certain: boolean): Scope {
        return this.hasFailed ? this : this.#with({ errors: [...this.errors, { origin, certain }] });
    }

    withErrors(errors: State['errors']): Scope {
        const stop = errors.findIndex(Struct.get('certain'));
        const pending = stop === -1 ? errors : errors.slice(0, stop + 1);
        return this.hasFailed || pending.length === 0 ? this : this.#with({ errors: [...this.errors, ...pending] });
    }

    recover(): Scope {
        return this.errors.length === 0 ? this : this.#with({ errors: [] });
    }

    // --- [FUNCTIONS]

    functions(name: string): readonly Callee[] {
        return Option.getOrElse(HashMap.get(this.#state.functions, name), () => [Option.none()]);
    }

    define(names: readonly string[], body: Stmt, script: Script): Scope {
        const callees = [Option.some({ body: Equal.byReferenceUnsafe(body), script })];
        return this.#with({
            functions: HashMap.setMany(
                this.#state.functions,
                names.values().map((name) => [name, callees] as const),
            ),
        });
    }

    forget(names: readonly string[]): Scope {
        return this.#with({ functions: HashMap.removeMany(this.#state.functions, names) });
    }

    call(positional: Scope['positional'], owned: readonly string[]): Scope {
        const saved = HashMap.fromIterable(owned.map((name) => [name, this.#variable(name)] as const));
        return this.#with({ positional, frames: [...this.#state.frames, { saved, options: Option.none() }] });
    }

    return({ positional }: Scope): Scope {
        const { frames, variables } = this.#state;
        const frame = frames.at(-1);
        return frame === undefined ? this.withPositional(positional) : this.#with({ positional, frames: frames.slice(0, -1), dialects: Option.getOrElse(frame.options, () => this.#state.dialects), variables: HashMap.union(variables, frame.saved) });
    }

    restore(names: readonly string[], before: Scope): Scope {
        return this.#with({
            variables: HashMap.setMany(
                this.#state.variables,
                names.values().map((name) => [name, before.#variable(name)] as const),
            ),
        });
    }

    // --- [ENVIRONMENT]

    enter(started: Scope, positional: Scope['positional'], name: string): Scope {
        const own = HashMap.filter(started.#state.variables, ({ exported }) => !exported);
        const passed = HashMap.filter(this.#state.variables, ({ exported, values }) => exported && !values.every(({ list }) => list));
        const inherited = HashMap.map(passed, (binding, key) => new Variable({ ...binding, ...Struct.pick(started.#variable(key), ['readonly', 'integer']) }));
        const { unlisted } = this.#state.unlisted.exported ? this.#state : started.#state;
        return started.#with({ variables: HashMap.union(own, inherited), unlisted, positional, name });
    }

    clear(value: Parameter): Scope {
        return this.#with({ variables: HashMap.filter(this.#state.variables, (_, name) => name === 'PWD'), unlisted: Variable.of(value, true) });
    }

    invalidateBindings(): Scope {
        const { functions } = this.#state;
        return this.invalidateVariables().#with({ functions: HashMap.map(functions, Array.union([Option.none()])), positional: Option.none() });
    }

    // --- [ALTERNATIVES]

    split(names: Iterable<string>): readonly Scope[] {
        return new Set(names).values().reduce<readonly Scope[]>(
            (scopes, name) => {
                const variable = this.#variable(name);
                return variable.values.length > 1 && scopes.length * variable.values.length <= this.limits.maxAlternatives ? Array.cartesianWith(scopes, variable.values, (scope, value) => scope.#with({ variables: HashMap.set(scope.#state.variables, name, new Variable({ ...variable, values: [value] })) })) : scopes;
            },
            this.#state.dialects.length === 1 ? [this] : this.#state.dialects.map((dialect) => this.#with({ dialects: [dialect] })),
        );
    }

    join(that: Scope, thresholds?: ReadonlySet<string>): Scope {
        const bounded = thresholds === undefined ? undefined : (texts: readonly string[]) => texts.length <= this.limits.maxAlternatives && texts.every((item) => thresholds.has(item));
        const merge = (own: Variable, other: Variable) => (own === other ? own : own.join(other, bounded));
        const { frames, variables, functions } = this.#state;
        const combined = frames === that.#state.frames ? frames : Array.zipWith(frames, that.#state.frames, (left, right) => ({ saved: combine(left.saved, right.saved, merge, Variable.unknown), options: Option.zipWith(left.options, right.options, include) }));
        const ended = () => (Option.contains(this.succeeded, false) && Option.contains(that.succeeded, false) ? Scope.failed : undecided);
        return this === that
            ? this
            : this.#with({
                  dialects: include(this.#state.dialects, that.#state.dialects),
                  variables: combine(variables, that.#state.variables, merge, this.#state.unlisted, that.#state.unlisted),
                  unlisted: merge(this.#state.unlisted, that.#state.unlisted),
                  functions: combine(functions, that.#state.functions, include, [Option.none()]),
                  frames: Equal.equals(frames, combined) ? frames : combined,
                  positional: Equal.equals(this.positional, that.positional) ? this.positional : Option.none(),
                  status: Equal.equals(this.status, that.status) ? this.status : ended(),
              });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const combine = <A>(left: HashMap.HashMap<string, A>, right: HashMap.HashMap<string, A>, merge: (a: A, b: A) => A, own: A, other = own) =>
    left === right
        ? left
        : new Set([...HashMap.keys(left), ...HashMap.keys(right)]).values().reduce((entries, name) => {
              const a = Option.getOrElse(HashMap.get(left, name), () => own);
              const b = Option.getOrElse(HashMap.get(right, name), () => other);
              const joined = merge(a, b);
              return a === joined ? entries : HashMap.set(entries, name, joined);
          }, left);

const include = <Own extends readonly unknown[]>(own: Own, other: Own) => (own === other ? own : Array.match(Array.differenceWith(Equal.equals)(other, own), { onEmpty: () => own, onNonEmpty: (added): Array.NonEmptyReadonlyArray<Own[number]> => Array.appendAll(own, added) }));

const mentions = (origins: HashSet.HashSet<Origin>, name: string): boolean => HashSet.some(origins, (origin) => origin._tag === 'Variable' && (origin.name === name || mentions(origin.origins, name)));
const flatten = (origins: HashSet.HashSet<Origin>): HashSet.HashSet<Origin> => HashSet.reduce(origins, HashSet.empty<Origin>(), (flat, origin) => (origin._tag === 'Variable' ? HashSet.union(flat, flatten(origin.origins)) : HashSet.add(flat, origin)));

const listPositional = ({ positional }: Scope): Parameter => Parameter.collect(Option.getOrElse(positional, () => [undecided]));

const specials: ReadonlyMap<string, (scope: Scope) => Parameter> = new Map([
    ['0', ({ name }: Scope) => Parameter.of(name)],
    ['#', ({ positional }: Scope) => Parameter.from(Option.map(positional, ({ length }) => `${length}`))],
    ['?', ({ status }: Scope) => status],
    ['$', () => undecided],
    ['-', () => undecided],
    ['@', listPositional],
    ['*', listPositional],
]);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scope };
