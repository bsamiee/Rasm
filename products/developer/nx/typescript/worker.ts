import { pathToFileURL } from 'node:url';
import { Array, Cause, Effect, Option, Predicate, Record, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const jsPlugins = Schema.Union([Schema.String, Schema.Struct({ specifier: Schema.String })]).pipe(Schema.Array, Schema.NullOr, Schema.optionalKey);
const Settings = Schema.Struct({
    jsPlugins,
    overrides: Schema.Struct({ files: Schema.String.pipe(Schema.Array, Schema.optionalKey), jsPlugins }).pipe(Schema.Array, Schema.optionalKey),
    options: Schema.Struct({ denyWarnings: Schema.optionalKey(Schema.Boolean), maxWarnings: Schema.optionalKey(Schema.Finite) }).pipe(Schema.optionalKey),
});
interface PackTask {
    readonly manifest?: object;
    readonly directory?: string;
}
type OxlintConfig = typeof Settings.Type & { readonly extends?: readonly (string | OxlintConfig)[] };
const OxlintConfig: Schema.Codec<OxlintConfig> = Schema.Struct({ ...Settings.fields, extends: Schema.Array(Schema.Union([Schema.String, Schema.suspend(() => OxlintConfig)])).pipe(Schema.optionalKey) });
const replies = { oxlint: Schema.Struct({ oxlint: OxlintConfig }), stylelint: Schema.Struct({ specifiers: Schema.Array(Schema.String) }), bench: Schema.Struct({ modes: Schema.Array(Schema.NonEmptyString) }), pack: Schema.Struct({ manifest: Schema.Record(Schema.String, Schema.Unknown) }) };
const decodeOxlint = Schema.decodeUnknownEffect(replies.oxlint);
const StylelintRaw = Schema.Struct({ extends: Schema.Union([Schema.String, Schema.Record(Schema.String, Schema.Unknown), Schema.Array(Schema.Unknown)]).pipe(Schema.optionalKey), plugins: Schema.Array(Schema.Unknown).pipe(Schema.optionalKey) });
const decodeStylelint = Schema.decodeUnknownEffect(StylelintRaw);
const PackHook = Schema.Struct({ hooks: Schema.Struct({ beforePacking: Schema.declare((value: unknown): value is (manifest: object, directory: string) => unknown => Predicate.isFunction(value)) }) });
const decodeHook = Schema.decodeUnknownOption(PackHook);
const decodePacked = Schema.decodeUnknownEffect(replies.pack);
const decodeBench = Schema.decodeUnknownOption(replies.bench);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readers = {
    oxlint: (module) => decodeOxlint({ oxlint: module['default'] }),
    stylelint: (module) => decodeStylelint(module['default']).pipe(Effect.map((cfg) => ({ specifiers: [...Array.ensure(cfg.extends ?? []), ...(cfg.plugins ?? [])].filter(Predicate.isString) }))),
    bench: (module, entry) => Effect.fromOption(decodeBench(module), () => new Cause.UnknownError(undefined, `${entry} exports no benchmark harness modes`)),
    pack: (module, entry, { manifest = {}, directory = '' }) =>
        Effect.tryPromise({ try: () => Promise.resolve(Option.match(decodeHook(module), { onNone: () => manifest, onSome: ({ hooks }) => hooks.beforePacking(manifest, directory) })), catch: (cause) => new Cause.UnknownError(cause, `${entry} beforePacking fails for ${directory}`) }).pipe(
            Effect.flatMap((packed) => decodePacked({ manifest: Predicate.isReadonlyObject(packed) ? Record.filter(packed, Predicate.isNotUndefined) : packed })),
        ),
} satisfies { readonly [K in keyof typeof replies]: (module: Record.ReadonlyRecord<string, unknown>, entry: string, task: PackTask) => Effect.Effect<(typeof replies)[K]['Type'], Schema.SchemaError | Cause.UnknownError> };

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const handle = Object.assign(
    ({ entry, kind, ...task }: PackTask & { readonly entry: string; readonly kind: keyof typeof readers }) =>
        Effect.tryPromise({ try: (): Promise<Record.ReadonlyRecord<string, unknown>> => import(pathToFileURL(entry).href), catch: (cause) => new Cause.UnknownError(cause, Error.isError(cause) ? cause.message : `${entry} does not load as a ${kind} module`) }).pipe(
            Effect.flatMap((module): Effect.Effect<object, Schema.SchemaError | Cause.UnknownError> => readers[kind](module, entry, task)),
        ),
    { replies, decodeOxlint },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { handle };
