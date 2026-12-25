import { Declaration } from '@rasm/object-model/declaration';
import { DeclarationCatalog } from '@rasm/object-model/declaration-catalog';
import { Array, Effect, FileSystem, Filter, flow, Option, Path, type PlatformError, Schema, SchemaGetter, String } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const TypeName = Schema.Trim.pipe(Schema.decodeTo(Schema.Option(Schema.String), { decode: SchemaGetter.transform(Option.liftPredicate(String.isNonEmpty)), encode: SchemaGetter.forbiddenEncoding }));
const Flag = Schema.Literals(['true', 'false']).transform([true, false]);
const Member = { name: Schema.String, dataType: TypeName, propKind: Schema.Literals(['class', 'instance']).transform([true, false]), async: Flag };
const Callable = Schema.Struct({ ...Member, params: Schema.Array(Schema.Struct({ name: Schema.optionalKey(Schema.String), dataType: TypeName, optional: Flag })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const isCallable = Schema.is(Callable);
const decode: (manifest: string) => Effect.Effect<DeclarationCatalog, Schema.SchemaError> = flow(
    Schema.decodeEffect(
        Schema.Struct({
            name: Schema.String,
            properties: Schema.Struct({ ...Member, propType: Schema.Literals(['readOnly', 'readWrite']).transform([true, false]) }).pipe(Schema.Array, Schema.NullOr),
            methods: Schema.Union([Callable, Schema.Struct({ propKind: Schema.Literal('constructor') })]).pipe(Schema.Array, Schema.NullOr),
        }).pipe(Schema.Array, Schema.fromJsonString),
    ),
    Effect.map((manifest) =>
        DeclarationCatalog.of(
            Array.map(manifest, ({ name, properties, methods }) => {
                const [callable, constructors] = Array.partition(methods ?? [], Filter.fromPredicate(isCallable));
                return Declaration.cases.Class.make({
                    name,
                    parents: [],
                    constructible: constructors.length > 0,
                    fields: Array.map(properties ?? [], ({ dataType, propKind, propType, ...field }) => Declaration.Field.make({ ...field, type: dataType, static: propKind, readonly: propType })),
                    methods: Array.map(callable, ({ dataType, propKind, params, ...method }) =>
                        Declaration.Method.make({ ...method, type: dataType, static: propKind, parameters: Array.map(params, (each, index) => Declaration.Parameter.make({ name: each.name ?? `arguments[${index}]`, type: each.dataType, optional: each.optional })) }),
                    ),
                });
            }),
        ),
    ),
);

const MediaEncoderDeclarations: { readonly decode: typeof decode; readonly read: (bundle: URL) => Effect.Effect<DeclarationCatalog, Schema.SchemaError | PlatformError.BadArgument | PlatformError.PlatformError, FileSystem.FileSystem | Path.Path> } = {
    decode,
    read: Effect.fnUntraced(function* (bundle: URL) {
        const [files, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        return yield* decode(yield* files.readFileString(yield* path.fromFileUrl(new URL('Contents/Resources/json/ScriptingAPIManifest.json', bundle))));
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaEncoderDeclarations };
