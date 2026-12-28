import { runProcess } from '@rasm/process/run';
import { Array, Effect, Equal, FileSystem, flow, Option, Order, Record, Schema, SchemaGetter, String, Struct } from 'effect';
import { Yaml } from 'effect/encoding';
import { CommandLine } from 'effect/process';
import { ShellError } from '#/errors';
import { Usage } from '#/programs/usage';

// --- [VALUES] --------------------------------------------------------------------------

const switches: ReadonlySet<string> = new Set(['bool', 'boolfunc', 'count']);
const specFlag = /^(?<names>-\S[^\s!&*,=?]*(?:, -\S[^\s!&*,=?]*)?)(?<modifiers>[!&*=?]*)$/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Pflag = Schema.Struct({ ...Struct.Record(['Longhand', 'Shorthand', 'NoOptDefVal'], Schema.optionalKey(Schema.String)), Type: Schema.String }).check(Schema.makeFilter(({ Longhand = '', Shorthand = '' }) => Longhand !== '' || Shorthand !== '' || 'long or short spelling'));
const Command: Schema.Codec<Usage, unknown> = Schema.Struct({
    Name: Schema.String,
    Aliases: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    ...Struct.Record(['LocalFlags', 'PersistentFlags'], Pflag.pipe(Schema.Array, Schema.optionalKey)),
    Commands: Schema.suspend(() => Command).pipe(Schema.Array, Schema.optionalKey),
}).pipe(
    Schema.decodeTo(Schema.toType(Usage), {
        decode: SchemaGetter.transform(({ Name, Aliases = [], LocalFlags = [], PersistentFlags = [], Commands = [] }) => Usage.from({ name: Name, aliases: Aliases, flags: LocalFlags.flatMap(fromPflag), inherited: PersistentFlags.flatMap(fromPflag), commands: Commands })),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const SpecFlags = Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Null, Schema.Struct({ nargs: Schema.optionalKey(Schema.Int) })])).pipe(Schema.NullOr, Schema.optionalKey);
const Spec: Schema.Codec<Usage, unknown> = Schema.Struct({
    name: Schema.String,
    aliases: Schema.String.pipe(Schema.Array, Schema.NullOr, Schema.optionalKey),
    flags: SpecFlags,
    persistentflags: SpecFlags,
    parsing: Schema.optionalKey(Schema.Literals(['interspersed', 'non-interspersed', 'disabled'])),
    commands: Schema.suspend(() => Spec).pipe(Schema.Array, Schema.NullOr, Schema.optionalKey),
}).pipe(
    Schema.decodeTo(Schema.toType(Usage), {
        decode: SchemaGetter.transform(({ name, aliases, flags, persistentflags, parsing, commands }) =>
            Usage.from({ name, aliases: aliases ?? [], flags: Record.toEntries(flags ?? {}).flatMap(fromSpec), inherited: Record.toEntries(persistentflags ?? {}).flatMap(fromSpec), interspersed: Option.map(Option.fromUndefinedOr(parsing), (mode) => (mode === 'non-interspersed' ? 0 : mode)), commands: commands ?? [] }),
        ),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const Completer = Schema.Struct({ group: Schema.String, ...Struct.Record(['overlay', 'spec'], Schema.optionalKey(Schema.String)) });

class Carapace extends Schema.Class<Carapace, { readonly brand: unique symbol }>('Carapace')({ version: Schema.String, completers: Schema.Record(Schema.String, Schema.Array(Completer)) }) {
    static readonly decodeExports = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ release: Carapace, programs: Schema.Record(Schema.String, Command) })));

    readonly groups: readonly string[] = Array.sort(new Set(Record.values(this.completers).flatMap((variants) => variants.filter(({ spec }) => spec === undefined).map(Struct.get('group')))), Order.String);

    // --- [DISCOVERY]

    static readonly #run = (args: readonly string[], env: Record.ReadonlyRecord<string, string> = {}) => Effect.map(runProcess(['carapace', ...args], { env: { CARAPACE_BRIDGES: '', ...env } }), Struct.get('stdout'));

    static readonly installed = Effect.all({ version: Effect.map(Carapace.#run(['--version']), (version) => version.trim()), completers: Effect.flatMap(Carapace.#run(['--list']), Schema.decodeEffect(Schema.fromJsonString(Carapace.fields.completers))) }, { concurrency: 'unbounded' }).pipe(
        Effect.map((release) => new Carapace(release)),
        Effect.asSome,
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        Effect.mapError(ShellError.from({ _tag: 'Unavailable' }, CommandLine.display(['carapace', '--version', '--list']))),
    );

    // --- [DESCRIPTIONS]

    static readonly #export = (program: string) =>
        Carapace.#run([program, 'export'], { XDG_CONFIG_HOME: '/' }).pipe(Effect.flatMap(flow(String.trim, Option.liftPredicate(String.isNonEmpty), Option.map(decodeExport), Effect.transposeOption)), Effect.mapError(ShellError.from({ _tag: 'Unavailable' }, CommandLine.display(['carapace', program, 'export']))));

    describe(program: string, catalog: Pick<Carapace, 'version' | 'groups'>) {
        const variants = Option.getOrElse(Record.get(this.completers, program), () => []);
        const groups = variants.filter(({ group, spec }) => group !== 'bridge' && spec === undefined);
        const bundled = this.version === catalog.version && Equal.equals(this.groups, catalog.groups);
        const paths = new Set(variants.flatMap(({ overlay, spec }) => [...Array.fromNullishOr(spec), ...Array.fromNullishOr(overlay)]));
        const specs = Effect.forEach(paths, (path) => FileSystem.FileSystem.use((fs) => fs.readFileString(path)).pipe(Effect.flatMap(flow(Yaml.parse, Effect.fromResult)), Effect.flatMap(decodeSpec), Effect.mapError(ShellError.from({ _tag: 'Unavailable' }, path))));
        const unix = groups.slice(1).some(({ group }) => group === 'unix') ? Carapace.#export(`${program}@unix`) : Effect.succeedNone;
        const host = bundled || groups.length === 0 ? Effect.succeedNone : Effect.all([Carapace.#export(program), unix], { concurrency: 'unbounded' }).pipe(Effect.map(([primary, shared]) => Option.map(primary, (usage) => Carapace.supplement(usage, shared))));
        return Effect.all({ host, specs });
    }

    static readonly supplement = (usage: Usage, unix: Option.Option<Usage>) =>
        Option.match(unix, {
            onNone: () => usage,
            onSome: ({ flags }) => {
                const additions = flags.flatMap(({ spellings, arity }) =>
                    flagsOf(
                        spellings.filter((spelling) => !Option.exists(usage.flag(spelling), (host) => host.arity !== arity || host.spellings.some((name) => !spellings.includes(name)))),
                        arity,
                    ),
                );
                return additions.length === 0 ? usage : Usage.from({ ...usage, flags: [...additions, ...usage.flags] });
            },
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeExport = Schema.decodeEffect(Schema.fromJsonString(Command));
const decodeSpec = Schema.decodeUnknownEffect(Spec);
const flagsOf = (spellings: readonly string[], arity: Usage['flags'][number]['arity']): Usage['flags'] => (Array.isReadonlyArrayNonEmpty(spellings) ? [{ spellings, arity }] : []);
const fromPflag = ({ Longhand = '', Shorthand = '', NoOptDefVal = '', Type }: typeof Pflag.Type) => {
    const required = switches.has(Type) ? 0 : 1;
    return flagsOf([...(Longhand === '' ? [] : [`--${Longhand}`]), ...(Shorthand === '' ? [] : [`-${Shorthand}`])], NoOptDefVal === '' ? required : 'delimited');
};
const fromSpec = ([key, value]: readonly [string, NonNullable<typeof SpecFlags.Type>[string]]) => {
    const { names, modifiers = '' } = specFlag.exec(key)?.groups ?? {};
    const nargs = typeof value === 'object' ? value?.nargs : undefined;
    const count = nargs === undefined || nargs === 0 ? 1 : nargs;
    const required = modifiers.includes('=') ? count : 0;
    return flagsOf(names?.split(', ') ?? [], modifiers.includes('?') ? 'delimited' : required);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Carapace };
