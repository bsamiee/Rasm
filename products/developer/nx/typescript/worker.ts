import { pathToFileURL } from 'node:url';
import { Array, Cause, Effect, Predicate, type Record, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const jsPlugins = Schema.Union([Schema.String, Schema.Struct({ specifier: Schema.String })]).pipe(Schema.Array, Schema.NullOr, Schema.optionalKey);
const Settings = Schema.Struct({
    jsPlugins,
    overrides: Schema.Struct({ files: Schema.String.pipe(Schema.Array, Schema.optionalKey), jsPlugins }).pipe(Schema.Array, Schema.optionalKey),
    options: Schema.Struct({ denyWarnings: Schema.optionalKey(Schema.Boolean), maxWarnings: Schema.optionalKey(Schema.Finite), typeAware: Schema.optionalKey(Schema.Boolean), typeCheck: Schema.optionalKey(Schema.Boolean) }).pipe(Schema.optionalKey),
});
type OxlintConfig = typeof Settings.Type & { readonly extends?: readonly (string | OxlintConfig)[] };
const OxlintConfig: Schema.Codec<OxlintConfig> = Schema.Struct({ ...Settings.fields, extends: Schema.Array(Schema.Union([Schema.String, Schema.suspend(() => OxlintConfig)])).pipe(Schema.optionalKey) });
const replies = { oxlint: Schema.Struct({ oxlint: OxlintConfig }), stylelint: Schema.Struct({ specifiers: Schema.Array(Schema.String) }), bench: Schema.Struct({ modes: Schema.Array(Schema.NonEmptyString) }) };
const decodeOxlint = Schema.decodeUnknownEffect(replies.oxlint);
const StylelintRaw = Schema.Struct({ extends: Schema.Union([Schema.String, Schema.Record(Schema.String, Schema.Unknown), Schema.Array(Schema.Unknown)]).pipe(Schema.optionalKey), plugins: Schema.Array(Schema.Unknown).pipe(Schema.optionalKey) });
const decodeStylelint = Schema.decodeUnknownEffect(StylelintRaw);
const decodeBench = Schema.decodeUnknownOption(replies.bench);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readers = {
    oxlint: (module) => decodeOxlint({ oxlint: module['default'] }),
    stylelint: (module) => decodeStylelint(module['default']).pipe(Effect.map((cfg) => ({ specifiers: [...Array.ensure(cfg.extends ?? []), ...(cfg.plugins ?? [])].filter(Predicate.isString) }))),
    bench: (module, entry) => Effect.fromOption(decodeBench(module), () => new Cause.UnknownError(undefined, `${entry} exports no benchmark harness modes`)),
} satisfies { readonly [K in keyof typeof replies]: (module: Record.ReadonlyRecord<string, unknown>, entry: string) => Effect.Effect<(typeof replies)[K]['Type'], Schema.SchemaError | Cause.UnknownError> };

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const handle = Object.assign(
    ({ entry, kind }: { readonly entry: string; readonly kind: keyof typeof readers }) =>
        Effect.tryPromise({ try: (): Promise<Record.ReadonlyRecord<string, unknown>> => import(pathToFileURL(entry).href), catch: (cause) => new Cause.UnknownError(cause, Error.isError(cause) ? cause.message : `${entry} does not load as a ${kind} module`) }).pipe(
            Effect.flatMap((module): Effect.Effect<object, Schema.SchemaError | Cause.UnknownError> => readers[kind](module, entry)),
        ),
    { replies, decodeOxlint },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { handle };
