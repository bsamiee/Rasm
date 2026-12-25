import { Array, Effect, Equal, Filter, Function, HashMap, Option, Predicate, pipe, Record, Result, Schema, SchemaGetter, String, Struct, Trie } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const marks = { none: '', one: '=', optional: '[=]', rest: '=...' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Encoded = Schema.Struct.Encoded<typeof fields> & { readonly commands?: readonly Encoded[] };

const Default = <S extends Schema.Top & Schema.WithoutConstructorDefault>(schema: S, encoded: S['Encoded'], decoded: S['~type.make.in']) =>
    Schema.optionalKey(Schema.toEncoded(schema)).pipe(Schema.decodeTo(schema.pipe(Schema.withConstructorDefault(Effect.succeed(decoded))), { decode: SchemaGetter.withDefault(Effect.succeed(encoded)), encode: SchemaGetter.transformOptional(Option.filter((value) => !Equal.equals(value, encoded))) }));
const List = <S extends Schema.Top>(item: S) => Default(Schema.Array(item), [], []);
const Optional = <S extends Schema.Top>(schema: S) => Schema.OptionFromOptionalKey(schema).pipe(Schema.withConstructorDefault(Effect.succeedNone));
const Argument = Schema.Struct({
    roles: List(Schema.Literals(['read', 'write', 'create', 'delete', 'execute', 'copy', 'directory', 'host', 'user', 'container', 'assignment', 'variable', 'unset', 'command', 'shell', 'script', 'code', 'placeholder', 'suffix'])),
    count: Default(Schema.Literals(['one', 'optional', 'rest', 'before']), 'one', 'one'),
    ...Struct.Record(['isRecursive', 'isKept', 'implicit', 'initial', 'remotes', 'isInputAppended'], Default(Schema.Boolean, false, false)),
    ...Struct.Record(['terminators', 'when', 'unless', 'only'], List(Schema.String)),
    placeholders: Optional(Schema.RegExp),
});
const Flag = Schema.Struct({ spellings: Schema.NonEmptyArray(Schema.String), arity: Schema.Literals(Struct.keys(marks)) });
const Synopsis = Schema.String.check(Schema.isPattern(/^(?:-\S+(?: |$))*$/v)).pipe(
    Schema.decodeTo(Schema.Array(Flag), {
        decode: SchemaGetter.transform((synopsis) =>
            Array.filter(synopsis.split(' '), String.isNonEmpty).map((text) => {
                const arity = Option.getOrElse(
                    Array.findFirst(['rest', 'optional', 'one'] as const, (counted) => text.endsWith(marks[counted])),
                    () => 'none' as const,
                );
                return { spellings: String.split(text.slice(0, text.length - marks[arity].length), '|'), arity };
            }),
        ),
        encode: SchemaGetter.transform((flags) => flags.map(({ spellings, arity }) => `${spellings.join('|')}${marks[arity]}`).join(' ')),
    }),
);
const fields = {
    name: Schema.String,
    aliases: List(Schema.String),
    ...Struct.Record(['flags', 'inherited'], Default(Synopsis, '', [])),
    values: Default(Schema.Record(Schema.String, Schema.ArrayEnsure(Argument)), {}, {}),
    operands: Argument.pipe(Schema.Array, Optional),
    ...Struct.Record(['input', 'output', 'clears'], Optional(Argument)),
    ...Struct.Record(['abbreviates', 'undashed'], Optional(Schema.Boolean)),
    interspersed: Optional(Schema.Natural),
};

class Usage extends Schema.Class<Usage, { readonly brand: unique symbol }>('@rasm/shell/Usage')(
    Schema.Struct({ ...fields, commands: List(Schema.suspend((): Schema.Codec<Usage, Encoded> => Usage)) }).check(
        Schema.makeFilter(({ flags, inherited }) => {
            const spellings = [...flags, ...inherited].flatMap(Struct.get('spellings'));
            return new Set(spellings).size === spellings.length || 'each spelling belongs to one flag';
        }),
    ),
) {
    static readonly blank = Usage.make({ name: '' });

    static from({ flags = [], inherited = [], ...rest }: ConstructorParameters<typeof Usage>[0]): Usage {
        const persistent = overlay([], inherited, true);
        return Usage.make({ ...rest, flags: overlay([], flags, true).filter(disjoint(persistent)), inherited: persistent });
    }

    get arguments(): readonly (typeof Argument.Type)[] {
        return [...Option.getOrElse(this.operands, () => []), ...Record.values(this.values).flat(), ...Option.toArray(this.input)];
    }

    flag(spelling: string): Option.Option<typeof Flag.Type> {
        const { spellings } = index(this);
        const abbreviated = Option.contains(this.abbreviates, true) && spelling.startsWith('--') ? pipe(Trie.valuesWithPrefix(spellings, spelling), Array.dedupe, Option.liftPredicate(Predicate.isTupleOf(1)), Option.map(Array.headNonEmpty)) : Option.none();
        return Option.orElse(Trie.get(spellings, spelling), () => abbreviated);
    }

    command(word: string): Option.Option<Usage> {
        const { commands, descend } = index(this);
        return Option.map(HashMap.get(commands, word), descend);
    }

    value({ spellings }: Pick<typeof Flag.Type, 'spellings'>): readonly (typeof Argument.Type)[] {
        return Option.getOrElse(
            Array.findFirst(spellings, (spelling) => Record.get(this.values, spelling)),
            () => [],
        );
    }

    merge(override: Usage): Usage {
        const [local, persistent] = Array.partition(override.flags, Filter.fromPredicate(disjoint(this.inherited)));
        const policies = Struct.pick(override, ['operands', 'input', 'output', 'clears', 'abbreviates', 'undashed', 'interspersed']);
        return Usage.make({
            ...this,
            ...Record.filter(policies, (policy) => Option.isSome<unknown>(policy)),
            aliases: Array.dedupe([...this.aliases, ...override.aliases]),
            flags: overlay(this.flags, local, false),
            inherited: overlay(this.inherited, [...persistent, ...override.inherited], false),
            values: { ...this.values, ...override.values },
            commands: Record.collect(Array.groupBy([...this.commands, ...override.commands], Struct.get('name')), (_, rows) => rows.reduce((base, row) => base.merge(row))),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const disjoint = (flags: Usage['flags']) => {
    const usedSpellings = new Set(flags.flatMap(Struct.get('spellings')));
    return ({ spellings }: Usage['flags'][number]) => usedSpellings.isDisjointFrom(new Set(spellings));
};

const overlay = (base: Usage['flags'], overrides: Usage['flags'], absorbs: boolean): Usage['flags'] =>
    overrides.reduce((flags, flag) => {
        const usedSpellings = new Set(flag.spellings);
        const [cut, whole] = Array.partition(flags, (existing) => {
            const spellings = new Set(existing.spellings);
            return usedSpellings.isDisjointFrom(spellings) ? Result.fail(existing) : Result.succeed({ arity: existing.arity, spellings: [...spellings.difference(usedSpellings)] });
        });
        const remainders = cut.flatMap(({ arity, spellings }) => (Array.isArrayNonEmpty(spellings) ? [{ arity, spellings }] : []));
        return [...whole, ...(absorbs ? [{ arity: flag.arity, spellings: Array.appendAll(flag.spellings, remainders.flatMap(Struct.get('spellings'))) }] : [...remainders, flag])];
    }, base);

const index = Function.memoize((usage: Usage) => ({
    spellings: Trie.fromIterable([...usage.flags, ...usage.inherited].flatMap((flag) => Array.cartesian(flag.spellings, [flag]))),
    commands: HashMap.fromIterable(usage.commands.flatMap((command) => Array.cartesian([...command.aliases, command.name], [command]))),
    descend: Function.memoize((child: Usage) => Usage.make({ ...child, inherited: overlay(usage.inherited.filter(disjoint(child.flags)), child.inherited, true), abbreviates: Option.orElse(child.abbreviates, () => usage.abbreviates), interspersed: Option.orElse(child.interspersed, () => usage.interspersed) })),
}));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Usage };
