import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, flow, Option, Order, pipe, Record, Schema, SchemaGetter, SchemaIssue, String, Struct } from 'effect';
import { Yaml } from 'effect/encoding';
import { CommandLine } from 'effect/process';
import { ShellError } from '#/errors';
import { Usage, UsageFlag } from '#/programs/usage';

// --- [VALUES] --------------------------------------------------------------------------

const switches: ReadonlySet<string> = new Set(['bool', 'boolfunc', 'boolSlice', 'count']);

// --- [TYPES] ---------------------------------------------------------------------------

const Pflag = Schema.Struct({ ...Struct.Record(['Longhand', 'Shorthand', 'NoOptDefVal'], Schema.optionalKey(Schema.String)), Type: Schema.String }).pipe(
    Schema.decodeTo(UsageFlag, {
        decode: SchemaGetter.transformEffect((declared, options) => {
            const valued = declared.NoOptDefVal === undefined ? ('one' as const) : ('optional' as const);
            const spellings = [...Array.fromNullishOr(declared.Longhand).map((name) => `--${name}`), ...Array.fromNullishOr(declared.Shorthand).map((name) => `-${name}`)];
            return Array.isReadonlyArrayNonEmpty(spellings) ? Effect.succeed({ spellings, arity: switches.has(declared.Type) ? 'none' : valued }) : Effect.fail(new SchemaIssue.InvalidValue({ expected: 'long or short spelling' }, declared, options));
        }),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const Command: Schema.Codec<Usage, unknown> = Schema.Struct({
    Name: Schema.String,
    Aliases: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    ...Struct.Record(['LocalFlags', 'PersistentFlags'], Pflag.pipe(Schema.Array, Schema.optionalKey)),
    Commands: Schema.suspend(() => Command).pipe(Schema.Array, Schema.optionalKey),
}).pipe(Schema.decodeTo(Schema.toType(Usage), { decode: SchemaGetter.transform(flow(Struct.renameKeys({ Name: 'name', Aliases: 'aliases', LocalFlags: 'flags', PersistentFlags: 'inherited', Commands: 'commands' }), Usage.from)), encode: SchemaGetter.forbiddenEncoding }));
const SpecFlags = Schema.Record(Schema.String, Schema.Unknown).pipe(
    Schema.decodeTo(UsageFlag.pipe(Schema.toType, Schema.Array), {
        decode: SchemaGetter.transform((held) =>
            Record.keys(held).flatMap((key) => {
                const spellings = key.match(/-[^\s!&*,=?]+/gv) ?? [];
                const valued = key.includes('=') ? ('one' as const) : ('none' as const);
                return Array.isReadonlyArrayNonEmpty(spellings) ? [{ spellings, arity: key.includes('?') ? ('optional' as const) : valued }] : [];
            }),
        ),
        encode: SchemaGetter.forbiddenEncoding,
    }),
    Schema.NullOr,
    Schema.optionalKey,
);
const Spec: Schema.Codec<Usage, unknown> = Schema.Struct({
    name: Schema.String,
    aliases: Schema.String.pipe(Schema.Array, Schema.NullOr, Schema.optionalKey),
    ...Struct.Record(['flags', 'persistentflags'], SpecFlags),
    commands: Schema.suspend(() => Spec).pipe(Schema.Array, Schema.NullOr, Schema.optionalKey),
}).pipe(Schema.decodeTo(Schema.toType(Usage), { decode: SchemaGetter.transform(({ name, aliases, flags, persistentflags, commands }) => Usage.from({ name, aliases: aliases ?? [], flags: flags ?? [], inherited: persistentflags ?? [], commands: commands ?? [] })), encode: SchemaGetter.forbiddenEncoding }));
const Completer = Schema.Struct({ group: Schema.String, ...Struct.Record(['overlay', 'spec'], Schema.optionalKey(Schema.String)) });
const decodeExport = Schema.decodeEffect(Schema.fromJsonString(Command));
const decodeSpec = Schema.decodeUnknownEffect(Spec);

class Carapace extends Schema.Opaque<Carapace>()(Schema.Struct({ version: Schema.String, completers: Schema.Record(Schema.String, Schema.Array(Completer)) })) {
    static readonly Exports = Schema.fromJsonString(Schema.Struct({ release: Carapace, programs: Schema.Record(Schema.String, Command) }));

    static readonly #run = (args: readonly string[], env: Record.ReadonlyRecord<string, string> = {}) => Effect.map(run(['carapace', ...args], { env: { CARAPACE_BRIDGES: '', ...env } }), Struct.get('stdout'));

    static readonly installed = Effect.all({ version: Effect.map(Carapace.#run(['--version']), (version) => version.trim()), completers: Effect.flatMap(Carapace.#run(['--list']), Schema.decodeEffect(Schema.fromJsonString(Carapace.fields.completers))) }, { concurrency: 'unbounded' }).pipe(
        Effect.asSome,
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        Effect.mapError(ShellError.from({ _tag: 'Host' }, CommandLine.display(['carapace', '--version', '--list']))),
    );

    static readonly describe = (program: string) =>
        Carapace.#run([program, 'export'], { XDG_CONFIG_HOME: '/' }).pipe(
            Effect.flatMap(flow(String.trim, Option.liftPredicate(String.isNonEmpty), Option.map(decodeExport), Effect.transposeOption)),
            Effect.mapError(ShellError.from({ _tag: 'Host' }, CommandLine.display(['carapace', program, 'export']))),
        );

    static readonly personal = (variants: Carapace['completers'][string]) =>
        Effect.forEach(Array.dedupe(variants.flatMap(({ overlay, spec }) => [...Array.fromNullishOr(spec), ...Array.fromNullishOr(overlay)])), (at) => FileSystem.FileSystem.use((fs) => fs.readFileString(at)).pipe(Effect.flatMap(flow(Yaml.parse, Effect.fromResult)), Effect.flatMap(decodeSpec), Effect.mapError(ShellError.from({ _tag: 'Host' }, at))));

    static readonly groups = ({ completers }: Carapace): readonly string[] =>
        pipe(
            Record.values(completers)
                .flat()
                .flatMap(({ group, spec }) => (spec === undefined ? [group] : [])),
            Array.dedupe,
            Array.sort(Order.String),
        );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Carapace };
