import { runProcess } from '@rasm/process/run';
import { Array, Effect, FileSystem, flow, Option, Order, Record, Schema, SchemaGetter, String, Struct } from 'effect';
import { Yaml } from 'effect/encoding';
import { CommandLine } from 'effect/process';
import { ShellError } from '#/errors';
import { Usage } from '#/programs/usage';

// --- [VALUES] --------------------------------------------------------------------------

const switches: ReadonlySet<string> = new Set(['bool', 'boolfunc', 'boolSlice', 'count']);

// --- [TYPES] ---------------------------------------------------------------------------

type Flag = Usage['flags'][number];

const Pflag = Schema.Struct({ Longhand: Schema.optionalKey(Schema.String), Shorthand: Schema.optionalKey(Schema.String), NoOptDefVal: Schema.optionalKey(Schema.String), Type: Schema.String }).check(
    Schema.makeFilter(({ Longhand, Shorthand }) => Longhand !== undefined || Shorthand !== undefined || 'long or short spelling'),
);
const Command: Schema.Codec<Usage, unknown> = Schema.Struct({
    Name: Schema.String,
    Aliases: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    ...Struct.Record(['LocalFlags', 'PersistentFlags'], Pflag.pipe(Schema.Array, Schema.optionalKey)),
    Commands: Schema.suspend(() => Command).pipe(Schema.Array, Schema.optionalKey),
}).pipe(
    Schema.decodeTo(Schema.toType(Usage), {
        decode: SchemaGetter.transform(({ Name: name, Aliases: aliases = [], LocalFlags: flags = [], PersistentFlags: inherited = [], Commands: commands = [] }) => Usage.from({ name, aliases, flags: flags.flatMap(fromPflag), inherited: inherited.flatMap(fromPflag), commands })),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const SpecFlags = Schema.Record(Schema.String, Schema.Unknown).pipe(Schema.NullOr, Schema.optionalKey);
const Spec: Schema.Codec<Usage, unknown> = Schema.Struct({ name: Schema.String, aliases: Schema.String.pipe(Schema.Array, Schema.NullOr, Schema.optionalKey), flags: SpecFlags, persistentflags: SpecFlags, commands: Schema.suspend(() => Spec).pipe(Schema.Array, Schema.NullOr, Schema.optionalKey) }).pipe(
    Schema.decodeTo(Schema.toType(Usage), {
        decode: SchemaGetter.transform(({ name, aliases, flags, persistentflags, commands }) => Usage.from({ name, aliases: aliases ?? [], flags: Record.keys(flags ?? {}).flatMap(fromSpec), inherited: Record.keys(persistentflags ?? {}).flatMap(fromSpec), commands: commands ?? [] })),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const Completer = Schema.Struct({ group: Schema.String, ...Struct.Record(['overlay', 'spec'], Schema.optionalKey(Schema.String)) });
const decodeExport = Schema.decodeEffect(Schema.fromJsonString(Command));
const decodeSpec = Schema.decodeUnknownEffect(Spec);

class Carapace extends Schema.Opaque<Carapace>()(Schema.Struct({ version: Schema.String, completers: Schema.Record(Schema.String, Schema.Array(Completer)) })) {
    static readonly Exports = Schema.fromJsonString(Schema.Struct({ release: Carapace, programs: Schema.Record(Schema.String, Command) }));

    static readonly #run = (args: readonly string[], env: Record.ReadonlyRecord<string, string> = {}) => Effect.map(runProcess(['carapace', ...args], { env: { CARAPACE_BRIDGES: '', ...env } }), Struct.get('stdout'));

    static readonly installed = Effect.all({ version: Effect.map(Carapace.#run(['--version']), (version) => version.trim()), completers: Effect.flatMap(Carapace.#run(['--list']), Schema.decodeEffect(Schema.fromJsonString(Carapace.fields.completers))) }, { concurrency: 'unbounded' }).pipe(
        Effect.asSome,
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        Effect.mapError(ShellError.from({ _tag: 'Unavailable' }, CommandLine.display(['carapace', '--version', '--list']))),
    );

    static readonly #export = (program: string) =>
        Carapace.#run([program, 'export'], { XDG_CONFIG_HOME: '/' }).pipe(Effect.flatMap(flow(String.trim, Option.liftPredicate(String.isNonEmpty), Option.map(decodeExport), Effect.transposeOption)), Effect.mapError(ShellError.from({ _tag: 'Unavailable' }, CommandLine.display(['carapace', program, 'export']))));

    static readonly describe = (program: string, variants: Carapace['completers'][string] = []) => {
        const groups = variants.filter(({ group, spec }) => group !== 'bridge' && spec === undefined);
        const unix = groups.slice(1).some(({ group }) => group === 'unix') ? Carapace.#export(`${program}@unix`) : Effect.succeedNone;
        return Effect.all([Carapace.#export(program), unix], { concurrency: 'unbounded' }).pipe(Effect.map(([primary, shared]) => Option.map(primary, (usage) => Carapace.supplement(usage, shared))));
    };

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
                return Usage.from({ ...usage, flags: [...additions, ...usage.flags] });
            },
        });

    static readonly userSpecs = (variants: Carapace['completers'][string]) =>
        Effect.forEach(Array.dedupe(variants.flatMap(({ overlay, spec }) => [...Array.fromNullishOr(spec), ...Array.fromNullishOr(overlay)])), (path) =>
            FileSystem.FileSystem.use((fs) => fs.readFileString(path)).pipe(Effect.flatMap(flow(Yaml.parse, Effect.fromResult)), Effect.flatMap(decodeSpec), Effect.mapError(ShellError.from({ _tag: 'Unavailable' }, path))),
        );

    static readonly groups = ({ completers }: Carapace): readonly string[] =>
        Array.sort(
            new Set(
                Record.values(completers)
                    .flat()
                    .flatMap(({ group, spec }) => (spec === undefined ? [group] : [])),
            ),
            Order.String,
        );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const flagsOf = (spellings: readonly string[], arity: Flag['arity']): readonly Flag[] => (Array.isReadonlyArrayNonEmpty(spellings) ? [{ spellings, arity }] : []);
const fromPflag = ({ Longhand, Shorthand, NoOptDefVal, Type }: typeof Pflag.Type) => {
    const valued = NoOptDefVal === undefined ? 'one' : 'optional';
    return flagsOf([...Array.fromNullishOr(Longhand).map((name) => `--${name}`), ...Array.fromNullishOr(Shorthand).map((name) => `-${name}`)], switches.has(Type) ? 'none' : valued);
};
const fromSpec = (key: string) => {
    const valued = key.includes('=') ? 'one' : 'none';
    return flagsOf(key.match(/-[^\s!&*,=?]+/gv) ?? [], key.includes('?') ? 'optional' : valued);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Carapace };
