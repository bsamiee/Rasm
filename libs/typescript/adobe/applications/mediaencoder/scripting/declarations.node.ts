import { Declaration } from '@rasm/object-model/declaration';
import { Array, Effect, FileSystem, Filter, Option, Path, type PlatformError, Record, Schema, SchemaGetter, String } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type ClassCatalog = ReturnType<typeof Declaration.catalog<typeof Declaration.cases.Class.Type>>;

// --- [MODELS] --------------------------------------------------------------------------

const BooleanText = Schema.Literals(['true', 'false']).transform([true, false]);
const Kind = Schema.Literals(['class', 'instance']).transform([true, false]);
const TrimmedText = Schema.Trim.pipe(Schema.decodeTo(Schema.Option(Schema.String), { decode: SchemaGetter.transform(Option.liftPredicate(String.isNonEmpty)), encode: SchemaGetter.forbiddenEncoding }));
const Callable = Schema.Struct({ name: Schema.String, dataType: TrimmedText, propKind: Kind, async: BooleanText, params: Schema.Array(Schema.Struct({ name: Schema.optionalKey(Schema.String), dataType: TrimmedText, optional: BooleanText })) });
const Constructor = Schema.Struct({ propKind: Schema.Literal('constructor') });
const Manifest = Schema.Struct({
    name: Schema.String,
    properties: Schema.Struct({ name: Schema.String, dataType: TrimmedText, propKind: Kind, propType: Schema.Literals(['readOnly', 'readWrite']).transform([true, false]), async: BooleanText }).pipe(Schema.Array, Schema.NullOr),
    methods: Schema.Union([Callable, Constructor]).pipe(Schema.Array, Schema.NullOr),
}).pipe(Schema.Array, Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const MediaEncoderDeclarations: {
    readonly decode: (text: string) => Effect.Effect<ClassCatalog, Schema.SchemaError>;
    readonly read: (bundle: URL) => Effect.Effect<ClassCatalog, Schema.SchemaError | PlatformError.BadArgument | PlatformError.PlatformError, FileSystem.FileSystem | Path.Path>;
} = {
    decode: Effect.fnUntraced(function* (text: string) {
        return Declaration.catalog<typeof Declaration.cases.Class.Type>(
            Record.fromIterableWith(yield* Schema.decodeEffect(Manifest)(text), ({ name, properties, methods }) => {
                const [callable, constructors] = Array.partition(methods ?? [], Filter.fromPredicate(Schema.is(Callable)));
                const fields = Array.map(properties ?? [], (each) => Declaration.Field.make({ name: each.name, type: each.dataType, static: each.propKind, async: each.async, readonly: each.propType }));
                return [
                    name,
                    Declaration.cases.Class.make({
                        name,
                        parents: [],
                        constructible: Array.isReadonlyArrayNonEmpty(constructors),
                        fields,
                        methods: Array.map(callable, (each) =>
                            Declaration.Method.make({
                                name: each.name,
                                type: each.dataType,
                                static: each.propKind,
                                async: each.async,
                                parameters: Array.map(each.params, (argument, index) => Declaration.Parameter.make({ name: argument.name ?? `arguments[${index}]`, type: argument.dataType, optional: argument.optional })),
                            }),
                        ),
                    }),
                ] as const;
            }),
        );
    }),
    read: Effect.fnUntraced(function* (bundle: URL) {
        const [files, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        return yield* MediaEncoderDeclarations.decode(yield* files.readFileString(yield* path.fromFileUrl(new URL('Contents/Resources/json/ScriptingAPIManifest.json', bundle))));
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { MediaEncoderDeclarations };
