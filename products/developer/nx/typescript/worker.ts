import { pathToFileURL } from 'node:url';
import { Array, Cause, Effect, Predicate, type Record, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type SerializedOxlint = {
    readonly jsPlugins: readonly string[];
    readonly overrides: readonly { readonly files?: readonly string[]; readonly jsPlugins: readonly string[] }[];
    readonly extends: readonly (string | SerializedOxlint)[];
    readonly options?: { readonly denyWarnings?: boolean; readonly maxWarnings?: number };
};

// --- [MODELS] --------------------------------------------------------------------------

const JsPlugins = Schema.Struct({ jsPlugins: Schema.Union([Schema.String, Schema.Struct({ specifier: Schema.String })]).pipe(Schema.Array, Schema.NullOr, Schema.optionalKey) });
const OxlintRaw = Schema.Struct({
    ...JsPlugins.fields,
    extends: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey),
    overrides: Schema.Struct({ ...JsPlugins.fields, files: Schema.String.pipe(Schema.Array, Schema.optionalKey) }).pipe(Schema.Array, Schema.optionalKey),
    options: Schema.Struct({ denyWarnings: Schema.optionalKey(Schema.Boolean), maxWarnings: Schema.optionalKey(Schema.Finite) }).pipe(Schema.optionalKey),
});
const StylelintRaw = Schema.Struct({ extends: Schema.Union([Schema.String, Schema.Record(Schema.String, Schema.Unknown), Schema.Array(Schema.Unknown)]).pipe(Schema.optionalKey), plugins: Schema.Array(Schema.Unknown).pipe(Schema.optionalKey) });
const BenchHarness = Schema.Struct({ modes: Schema.NonEmptyArray(Schema.NonEmptyString) });
const decodeOxlint = Schema.decodeUnknownEffect(OxlintRaw);
const decodeStylelint = Schema.decodeUnknownEffect(StylelintRaw);
const decodeBenchHarness = Schema.decodeUnknownOption(BenchHarness);

// --- [OPERATIONS] ----------------------------------------------------------------------

const pluginSpecifiers = (plugins: (typeof JsPlugins.Type)['jsPlugins']) => (plugins ?? []).map((entry) => (Predicate.isString(entry) ? entry : entry.specifier));

const serializeOxlint = (raw: unknown): Effect.Effect<SerializedOxlint, Schema.SchemaError> =>
    decodeOxlint(raw).pipe(
        Effect.flatMap(({ jsPlugins, overrides = [], extends: bases = [], options }) =>
            Effect.forEach(bases, (base): Effect.Effect<string | SerializedOxlint, Schema.SchemaError> => (Predicate.isString(base) ? Effect.succeed(base) : serializeOxlint(base))).pipe(
                Effect.map((serializedExtends) => ({ jsPlugins: pluginSpecifiers(jsPlugins), overrides: overrides.map((row) => ({ ...(row.files !== undefined && { files: row.files }), jsPlugins: pluginSpecifiers(row.jsPlugins) })), extends: serializedExtends, ...(options !== undefined && { options }) })),
            ),
        ),
    );

const readers = {
    oxlint: (module) => serializeOxlint(module['default']).pipe(Effect.map((oxlint) => ({ oxlint }))),
    stylelint: (module) => decodeStylelint(module['default']).pipe(Effect.map((cfg) => ({ specifiers: [...Array.ensure(cfg.extends ?? []), ...(cfg.plugins ?? [])].filter(Predicate.isString) }))),
    bench: (module, entry) => Effect.fromOption(decodeBenchHarness(module), () => new Cause.UnknownError(undefined, `${entry} exports no benchmark harness modes`)),
} satisfies Record.ReadonlyRecord<string, (module: Record.ReadonlyRecord<string, unknown>, entry: string) => unknown>;

// --- [COMPOSITION] ---------------------------------------------------------------------

const handle = ({ entry, kind }: { readonly entry: string; readonly kind: keyof typeof readers }) =>
    Effect.tryPromise({ try: (): Promise<Record.ReadonlyRecord<string, unknown>> => import(pathToFileURL(entry).href), catch: (cause) => new Cause.UnknownError(cause, `${entry} does not load as a ${kind} module`) }).pipe(
        Effect.flatMap((module): Effect.Effect<object, Schema.SchemaError | Cause.UnknownError> => readers[kind](module, entry)),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { handle };
