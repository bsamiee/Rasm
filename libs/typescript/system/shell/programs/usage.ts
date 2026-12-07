import { Array, Effect, Equal, Filter, Function, HashMap, Option, Predicate, pipe, Record, Result, Schema, SchemaGetter, Struct, Trie } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Arity = 'none' | 'one' | 'optional' | 'rest';
type Role = 'read' | 'write' | 'create' | 'delete' | 'execute' | 'copy' | 'directory' | 'host' | 'user' | 'container' | 'assignment' | 'variable' | 'unset' | 'command' | 'shell' | 'script' | 'code' | 'placeholder';
type EncodedFlag = readonly [Arity, string, ...string[]];
type EncodedSlot = { readonly roles?: readonly Role[]; readonly count?: Exclude<Arity, 'none'>; readonly tree?: boolean; readonly appends?: boolean; readonly ends?: readonly string[]; readonly when?: readonly string[]; readonly unless?: readonly string[]; readonly holes?: RegExp };
type Encoded = {
    readonly name: string;
    readonly aliases?: readonly string[];
    readonly flags?: readonly EncodedFlag[];
    readonly inherited?: readonly EncodedFlag[];
    readonly values?: Record.ReadonlyRecord<string, EncodedSlot>;
    readonly operands?: readonly EncodedSlot[];
    readonly input?: EncodedSlot;
    readonly output?: EncodedSlot;
    readonly abbreviates?: boolean;
    readonly interspersed?: boolean;
    readonly commands?: readonly Encoded[];
};

// --- [MODELS] --------------------------------------------------------------------------

const Default = <S extends Schema.Top & Schema.WithoutConstructorDefault>(schema: S, value: S['Encoded'] & S['~type.make.in']) =>
    schema.pipe(Schema.toEncoded, Schema.optionalKey, Schema.decodeTo(schema, { decode: SchemaGetter.withDefault(Effect.succeed(value)), encode: SchemaGetter.transformOptional(Option.filter((held) => !Equal.equals(held, value))) }), Schema.withConstructorDefault(Effect.succeed(value)));
const List = <S extends Schema.Top>(item: S) => Default(Schema.Array(item), []);
const Optional = <S extends Schema.Top>(schema: S) => Schema.OptionFromOptionalKey(schema).pipe(Schema.withConstructorDefault(Effect.succeedNone));
const Arity = Schema.Literals(['none', 'one', 'optional', 'rest']);
class Slot extends Schema.Opaque<Slot>()(
    Schema.Struct({
        roles: List(Schema.Literals(['read', 'write', 'create', 'delete', 'execute', 'copy', 'directory', 'host', 'user', 'container', 'assignment', 'variable', 'unset', 'command', 'shell', 'script', 'code', 'placeholder'])),
        count: Default(Arity.pick(['one', 'optional', 'rest']), 'one'),
        ...Struct.Record(['tree', 'appends'], Default(Schema.Boolean, false)),
        ...Struct.Record(['ends', 'when', 'unless'], List(Schema.String)),
        holes: Optional(Schema.RegExp),
    }),
) {}
class Flag extends Schema.Opaque<Flag>()(Schema.Struct({ spellings: Schema.NonEmptyArray(Schema.String), arity: Arity })) {}
const FlagFromTuple = Schema.TupleWithRest(Schema.Tuple([Arity, Schema.String]), [Schema.String]).pipe(
    Schema.decodeTo(Flag, {
        decode: SchemaGetter.transform(([arity, first, ...rest]) => ({ spellings: Array.make(first, ...rest), arity })),
        encode: SchemaGetter.transform(({ spellings, arity }) => [arity, ...spellings] as const),
    }),
);

class Usage extends Schema.Class<Usage, { readonly brand: unique symbol }>('@rasm/shell/Usage')(
    Schema.Struct({
        name: Schema.String,
        aliases: List(Schema.String),
        ...Struct.Record(['flags', 'inherited'], List(FlagFromTuple)),
        values: Default(Schema.Record(Schema.String, Slot), {}),
        operands: Slot.pipe(Schema.Array, Optional),
        ...Struct.Record(['input', 'output'], Optional(Slot)),
        ...Struct.Record(['abbreviates', 'interspersed'], Optional(Schema.Boolean)),
        commands: List(Schema.suspend((): Schema.Codec<Usage, Encoded> => Usage)),
    }).check(
        Schema.makeFilter(({ flags, inherited }) => {
            const spellings = [...flags, ...inherited].flatMap(Struct.get('spellings'));
            return new Set(spellings).size === spellings.length || 'each spelling belongs to one flag';
        }),
    ),
) {
    // --- [CONSTRUCTION]

    static readonly Flag = Flag;
    static readonly blank = Usage.make({ name: '' });

    static from({ name, aliases = [], flags = [], inherited = [], commands = [] }: { readonly name: string; readonly aliases?: readonly string[] | undefined; readonly flags?: readonly Flag[] | undefined; readonly inherited?: readonly Flag[] | undefined; readonly commands?: readonly Usage[] | undefined }): Usage {
        const persistent = overlay([], inherited, true);
        return Usage.make({ name, aliases, flags: overlay([], flags, true).filter(disjoint(persistent)), inherited: persistent, commands });
    }

    // --- [READING]

    flag(spelling: string): Option.Option<Flag> {
        const { spellings } = index(this);
        const abbreviates = Option.contains(this.abbreviates, true) && spelling.startsWith('--');
        return Trie.get(spellings, spelling).pipe(Option.orElse(() => (abbreviates ? pipe(Trie.valuesWithPrefix(spellings, spelling), Array.dedupe, Option.liftPredicate(Predicate.isTupleOf(1)), Option.map(Array.headNonEmpty)) : Option.none())));
    }

    command(word: string): Option.Option<Usage> {
        const { commands, descend } = index(this);
        return commands.pipe(HashMap.get(word), Option.map(descend));
    }

    value(flag: Pick<Flag, 'spellings'>): Option.Option<Slot> {
        return Array.findFirst(flag.spellings, (spelling) => Record.get(this.values, spelling));
    }

    // --- [LAYERING]

    merge(over: Usage): Usage {
        const [local, persistent] = Array.partition(over.flags, Filter.fromPredicate(disjoint(this.inherited)));
        return Usage.make({
            name: this.name,
            aliases: Array.dedupe([...this.aliases, ...over.aliases]),
            flags: overlay(this.flags, local, false),
            inherited: overlay(this.inherited, [...persistent, ...over.inherited], false),
            values: { ...this.values, ...over.values },
            operands: Option.firstSomeOf([over.operands, this.operands]),
            input: Option.firstSomeOf([over.input, this.input]),
            output: Option.firstSomeOf([over.output, this.output]),
            abbreviates: Option.firstSomeOf([over.abbreviates, this.abbreviates]),
            interspersed: Option.firstSomeOf([over.interspersed, this.interspersed]),
            commands: Record.collect(Array.groupBy([...this.commands, ...over.commands], Struct.get('name')), (_, rows) => rows.reduce((base, row) => base.merge(row))),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const disjoint = (flags: readonly Flag[]) => {
    const taken = new Set(flags.flatMap(Struct.get('spellings')));
    return ({ spellings }: Flag) => taken.isDisjointFrom(new Set(spellings));
};

const overlay = (base: readonly Flag[], over: readonly Flag[], absorbs: boolean): readonly Flag[] =>
    over.reduce((flags, flag) => {
        const taken = new Set(flag.spellings);
        const [cut, whole] = Array.partition(flags, (held) => {
            const spellings = new Set(held.spellings);
            return taken.isDisjointFrom(spellings) ? Result.fail(held) : Result.succeed({ arity: held.arity, spellings: [...spellings.difference(taken)] });
        });
        const kept = cut.flatMap(({ arity, spellings }) => (Array.isArrayNonEmpty(spellings) ? [{ arity, spellings }] : []));
        return [...whole, ...(absorbs ? [{ arity: flag.arity, spellings: Array.appendAll(flag.spellings, kept.flatMap(Struct.get('spellings'))) }] : [...kept, flag])];
    }, base);

const index = Function.memoize((usage: Usage) => ({
    spellings: Trie.fromIterable([...usage.flags, ...usage.inherited].flatMap((flag) => Array.cartesian(flag.spellings, [flag]))),
    commands: HashMap.fromIterable(usage.commands.flatMap((command) => Array.cartesian([...command.aliases, command.name], [command]))),
    descend: Function.memoize((child: Usage) =>
        Usage.make({
            ...child,
            inherited: overlay(usage.inherited.filter(disjoint(child.flags)), child.inherited, true),
            abbreviates: Option.firstSomeOf([child.abbreviates, usage.abbreviates]),
            interspersed: Option.firstSomeOf([child.interspersed, usage.interspersed]),
        }),
    ),
}));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Usage };
