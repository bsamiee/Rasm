import { run } from '@rasm/process/child/run';
import { Array, Effect, flow, Option, Order, pipe, Record, Schema, SchemaGetter, SchemaIssue, String, Struct } from 'effect';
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
const Completer = Schema.Struct({ group: Schema.String, ...Struct.Record(['choice', 'overlay', 'spec'], Schema.optionalKey(Schema.String)) });
const decodeExport = Schema.decodeEffect(Schema.fromJsonString(Command));

class Carapace extends Schema.Opaque<Carapace>()(Schema.Struct({ version: Schema.String, completers: Schema.Record(Schema.String, Schema.Array(Completer)) })) {
    static readonly Exports = Schema.fromJsonString(Schema.Struct({ release: Carapace, programs: Schema.Record(Schema.String, Command) }));

    static readonly #run = (...args: readonly string[]) => Effect.map(run(['carapace', ...args], { env: { CARAPACE_BRIDGES: '' } }), Struct.get('stdout'));

    static readonly installed = Effect.all({ version: Effect.map(Carapace.#run('--version'), (version) => version.trim()), completers: Effect.flatMap(Carapace.#run('--list'), Schema.decodeEffect(Schema.fromJsonString(Carapace.fields.completers))) }, { concurrency: 'unbounded' }).pipe(
        Effect.asSome,
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        Effect.mapError(ShellError.from({ _tag: 'Host' }, CommandLine.display(['carapace', '--version', '--list']))),
    );

    static readonly describe = (program: string) =>
        Carapace.#run(program, 'export').pipe(Effect.flatMap(flow(String.trim, Option.liftPredicate(String.isNonEmpty), Option.map(decodeExport), Effect.transposeOption)), Effect.mapError(ShellError.from({ _tag: 'Host' }, CommandLine.display(['carapace', program, 'export']))));

    static readonly groups = ({ completers }: Carapace): readonly string[] =>
        pipe(
            Record.values(completers)
                .flat()
                .flatMap(({ group, spec }) => (spec === undefined ? [group] : [])),
            Array.dedupe,
            Array.sort(Order.String),
        );

    static readonly isCustomized = ({ choice, overlay, spec }: typeof Completer.Type) => (choice ?? overlay ?? spec) !== undefined;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Carapace };
