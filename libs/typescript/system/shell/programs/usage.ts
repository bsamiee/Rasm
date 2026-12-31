import { Array, Effect, Equal, Filter, Function, Iterable, Option, Record, Schema, SchemaGetter, String, Struct, Trie } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const arityMarks = { optional: '[=]', delimited: '=?', rest: '=...' } as const;
const namedArities = Struct.keys(arityMarks);

// --- [TYPES] ---------------------------------------------------------------------------

type Encoded = Schema.Struct.Encoded<typeof fields> & { readonly commands?: readonly Encoded[] };

const Default = <S extends Schema.Top & Schema.WithoutConstructorDefault>(schema: S, encoded: S['Encoded'], decoded: S['~type.make.in']) =>
    Schema.optionalKey(Schema.toEncoded(schema)).pipe(Schema.decodeTo(schema.pipe(Schema.withConstructorDefault(Effect.succeed(decoded))), { decode: SchemaGetter.withDefault(Effect.succeed(encoded)), encode: SchemaGetter.transformOptional(Option.filter((value) => !Equal.equals(value, encoded))) }));

const List = <S extends Schema.Top>(item: S) => Default(Schema.Array(item), [], []);
const Optional = <S extends Schema.Top>(schema: S) => Schema.OptionFromOptionalKey(schema).pipe(Schema.withConstructorDefault(Effect.succeedNone));

const Argument = Schema.Struct({
    roles: List(Schema.Literals(['read', 'write', 'create', 'delete', 'execute', 'copy', 'directory', 'host', 'user', 'container', 'assignment', 'variable', 'unset', 'command', 'shell', 'script', 'code', 'placeholder', 'suffix'])),
    count: Default(Schema.Literals(['one', 'optional', 'rest', 'before']), 'one', 'one'),
    ...Struct.Record(['isRecursive', 'isKept', 'implicit', 'initial', 'remotes', 'isInputAppended', 'filesOnly'], Default(Schema.Boolean, false, false)),
    ...Struct.Record(['terminators', 'when', 'unless', 'only'], List(Schema.String)),
    minimumOperands: Default(Schema.Natural, 0, 0),
    placeholders: Optional(Schema.RegExp),
});

const Flag = Schema.Struct({ spellings: Schema.NonEmptyArray(Schema.String), arity: Schema.Union([Schema.Int, Schema.Literals(namedArities)]) });

const unique = (flags: readonly (typeof Flag.Type)[]) => {
    const spellings = flags.flatMap(Struct.get('spellings'));
    return new Set(spellings).size === spellings.length;
};

const Synopsis = Schema.String.check(Schema.isPattern(/^(?:-\S+(?: |$))*$/v)).pipe(
    Schema.decodeTo(Schema.Array(Flag), {
        decode: SchemaGetter.transform((synopsis) =>
            synopsis
                .split(' ')
                .filter(String.isNonEmpty)
                .map((flag) => {
                    const kind = namedArities.find((name) => flag.endsWith(arityMarks[name]));
                    const mark = kind === undefined ? (/[=](?:-?\d+)?$/v.exec(flag)?.[0] ?? '') : arityMarks[kind];
                    return { spellings: String.split(flag.slice(0, flag.length - mark.length), /\|(?=-)/v), arity: kind ?? (mark === '=' ? 1 : Number(mark.slice(1))) };
                }),
        ),
        encode: SchemaGetter.transform((flags) => flags.map(({ spellings, arity }) => `${spellings.join('|')}${typeof arity === 'number' ? (['', '='][arity] ?? `=${arity}`) : arityMarks[arity]}`).join(' ')),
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
    interspersed: Optional(Schema.Union([Schema.Natural, Schema.Literals(['interspersed', 'disabled'])])),
};

class Usage extends Schema.Class<Usage, { readonly brand: unique symbol }>('@rasm/shell/Usage')(
    Schema.Struct({ ...fields, commands: List(Schema.suspend((): Schema.Codec<Usage, Encoded> => Usage)) }).check(Schema.makeFilter(({ flags, inherited }) => unique([...flags, ...inherited]) || 'each spelling belongs to one flag')),
) {
    static readonly blank = Usage.make({ name: '' });

    static from({ flags = [], inherited = [], ...rest }: ConstructorParameters<typeof Usage>[0]): Usage {
        const persistent = combine(inherited);
        return Usage.make({ ...rest, flags: exclude(combine(flags), spellingsOf(persistent)), inherited: persistent });
    }

    get arguments(): readonly (typeof Argument.Type)[] {
        return [...Option.getOrElse(this.operands, () => []), ...Record.values(this.values).flat(), ...Option.toArray(this.input)];
    }

    // --- [LOOKUP]

    flag(spelling: string): Option.Option<typeof Flag.Type> {
        const { spellings } = index(this);
        const exact = Trie.get(spellings, spelling);
        const abbreviate = () => {
            const matches = Trie.valuesWithPrefix(spellings, spelling);
            return Option.filter(Option.fromIterable(matches), (first) => !Iterable.some(matches, (flag) => flag !== first));
        };
        return Option.contains(this.abbreviates, true) && spelling.startsWith('--') ? Option.orElse(exact, abbreviate) : exact;
    }

    command(word: string): Option.Option<Usage> {
        const { commands, descend } = index(this);
        return Option.map(Option.fromUndefinedOr(commands.get(word)), descend);
    }

    value(spellings: readonly string[]): readonly (typeof Argument.Type)[] {
        return Option.getOrElse(alternatives(this, spellings), () => []);
    }

    // --- [OVERRIDES]

    merge(override: Usage): Usage {
        const [local, persistent] = Array.partition(override.flags, disjoint(this.inherited));
        const replaced = [...override.flags, ...override.inherited];
        const hidden = spellingsOf(replaced);
        const flags = exclude(this.flags, hidden);
        const inherited = exclude(this.inherited, hidden);
        const policies = Struct.pick(override, ['operands', 'input', 'output', 'clears', 'abbreviates', 'undashed', 'interspersed']);
        return Usage.make({
            ...this,
            ...Record.filter(policies, (policy) => Option.isSome<unknown>(policy)),
            aliases: Array.dedupe([...this.aliases, ...override.aliases]),
            flags: [...flags, ...local],
            inherited: [...inherited, ...persistent, ...override.inherited],
            values: { ...this.values, ...valuesFor(this, [...flags, ...inherited, ...replaced], override) },
            commands:
                override.commands.length === 0
                    ? this.commands
                    : Record.collect(
                          Array.groupBy([...this.commands, ...override.commands], ({ name }) => index(this).commands.get(name)?.name ?? name),
                          (_, rows) => rows.reduce((base, row) => base.merge(row)),
                      ),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const spellingsOf = (flags: Usage['flags']) => new Set(flags.values().flatMap(Struct.get('spellings')));

const disjoint = (flags: Usage['flags']) => {
    const used = spellingsOf(flags);
    return Filter.fromPredicate(({ spellings }: Usage['flags'][number]) => !spellings.some((name) => used.has(name)));
};

const exclude = (flags: Usage['flags'], used: ReadonlySet<string>): Usage['flags'] =>
    used.size === 0
        ? flags
        : flags.flatMap(({ spellings, arity }) => {
              const visible = spellings.filter((name) => !used.has(name));
              return Array.isArrayNonEmpty(visible) ? [{ arity, spellings: visible }] : [];
          });

const combine = (flags: Usage['flags']): Usage['flags'] =>
    unique(flags)
        ? flags
        : flags.reduce<Usage['flags']>((prior, flag) => {
              const [whole, shared] = Array.partition(prior, disjoint([flag]));
              const spellings = Array.dedupe(Array.appendAll(flag.spellings, shared.flatMap(Struct.get('spellings'))));
              return [...whole, { arity: flag.arity, spellings }];
          }, []);

const alternatives = (usage: Usage, spellings: readonly string[]) => Array.findFirst(spellings, (name) => Record.get(usage.values, name));

const valuesFor = (usage: Usage, visible: Usage['flags'], override: Usage): Usage['values'] => {
    const transfer = ({ spellings }: Usage['flags'][number]) => {
        const original = () => Option.flatMap(Trie.get(index(usage).spellings, spellings[0]), (flag) => alternatives(usage, flag.spellings));
        return Option.map(Option.orElse(alternatives(override, spellings), original), (values) => [spellings[0], values] as const);
    };
    return Record.isEmptyReadonlyRecord(usage.values) ? override.values : { ...Record.fromEntries(Iterable.getSomes(visible.values().map(transfer))), ...override.values };
};

const index = Function.memoize((usage: Usage) => ({
    spellings: Trie.fromIterable([...usage.flags, ...usage.inherited].flatMap((flag) => Array.cartesian(flag.spellings, [flag]))),
    commands: new Map([...usage.commands.flatMap((command) => Array.cartesian(command.aliases, [command])), ...usage.commands.map((command) => [command.name, command] as const)]),
    descend: Function.memoize((child: Usage) => {
        const visible = exclude(usage.inherited, spellingsOf([...child.flags, ...child.inherited]));
        return Usage.make({ ...child, inherited: [...visible, ...child.inherited], values: valuesFor(usage, visible, child), abbreviates: Option.orElse(child.abbreviates, () => usage.abbreviates), interspersed: Option.orElse(child.interspersed, () => usage.interspersed) });
    }),
}));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Usage };
