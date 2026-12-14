import { run } from '@rasm/process/child/run';
import { Array, Effect, flow, Option, Order, pipe, Record, Schema, SchemaGetter, SchemaIssue, String, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { ShellError } from '#/errors';
import { Usage } from '#/programs/usage';

// --- [CONSTANTS] -----------------------------------------------------------------------

const switches: ReadonlySet<string> = new Set(['bool', 'boolfunc', 'boolSlice', 'count']);

// --- [MODELS] --------------------------------------------------------------------------

const Pflag = Schema.Struct({
    ...Struct.Record(['Longhand', 'Shorthand', 'NoOptDefVal'], Schema.optionalKey(Schema.String)),
    Type: Schema.String,
}).pipe(
    Schema.decodeTo(Usage.Flag, {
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
}).pipe(
    Schema.decodeTo(Schema.toType(Usage), {
        decode: SchemaGetter.transform(flow(Struct.renameKeys({ Name: 'name', Aliases: 'aliases', LocalFlags: 'flags', PersistentFlags: 'inherited', Commands: 'commands' }), Usage.from)),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const decodeListing = Schema.decodeEffect(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Array(Schema.Struct({ group: Schema.String })))));
const decodeExport = Schema.decodeEffect(Schema.fromJsonString(Command));

class Carapace extends Schema.Opaque<Carapace>()(
    Schema.Struct({
        version: Schema.String,
        groups: Schema.Array(Schema.String),
        programs: Schema.Record(Schema.String, Usage),
    }),
) {
    static readonly #run = (...args: readonly string[]) => Effect.map(run(['carapace', ...args], { env: { CARAPACE_BRIDGES: '' } }), Struct.get('stdout'));

    static readonly #hostError = (program: string) => ShellError.from({ _tag: 'Host' }, CommandLine.display(['carapace', program, 'export']));

    static readonly decode = flow(String.trim, Option.liftPredicate(String.isNonEmpty), Option.map(decodeExport), Effect.transposeOption);

    static readonly export = (program: string) => Carapace.#run(program, 'export').pipe(Effect.mapError(Carapace.#hostError(program)));

    static readonly release = Effect.gen(function* () {
        const [version, completers] = yield* Effect.all([Carapace.#run('--version'), Effect.flatMap(Carapace.#run('--list'), decodeListing)], { concurrency: 'unbounded' });
        return {
            version: version.trim(),
            groups: pipe(Record.values(completers).flatMap(Array.map(Struct.get('group'))), Array.dedupe, Array.sort(Order.String)),
            completers,
        };
    }).pipe(
        Effect.asSome,
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        Effect.mapError(ShellError.from({ _tag: 'Host' }, CommandLine.display(['carapace', '--version', '--list']))),
    );

    static readonly describe = (program: string) => Carapace.export(program).pipe(Effect.flatMap((raw) => Carapace.decode(raw).pipe(Effect.mapError(Carapace.#hostError(program)))));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Carapace };
