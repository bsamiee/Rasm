import { Declaration } from '@rasm/object-model/declaration';
import { Array, Effect, FileSystem, Filter, Option, Path, Record, Schema, String } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Flag = <const T extends string, const F extends string>(truthy: T, falsy: F) => Schema.Union([Schema.Literal(truthy).transform(true), Schema.Literal(falsy).transform(false)]);
const BooleanText = Flag('true', 'false');
const Kind = Flag('class', 'instance');
const Callable = Schema.Struct({ name: Schema.String, dataType: Schema.String, propKind: Kind, async: BooleanText, params: Schema.Array(Schema.Struct({ name: Schema.optionalKey(Schema.String), dataType: Schema.String, optional: BooleanText })) });
const Constructor = Schema.Struct({ propKind: Schema.Literal('constructor') });
class Entry extends Schema.Opaque<Entry, { readonly brand: unique symbol }>()(
    Schema.Struct({
        name: Schema.String,
        properties: Schema.Struct({ name: Schema.String, dataType: Schema.String, propKind: Kind, propType: Flag('readOnly', 'readWrite'), async: BooleanText }).pipe(Schema.Array, Schema.NullOr),
        methods: Schema.Union([Callable, Constructor]).pipe(Schema.Array, Schema.NullOr),
    }),
) {}
const Manifest = Entry.pipe(Schema.Array, Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const nonEmpty = (text: string | undefined) => Option.filter(Option.map(Option.fromUndefinedOr(text), String.trim), String.isNonEmpty);
const entry = ({ name, properties, methods }: Entry) => {
    const [callable, constructors] = Array.partition(methods ?? [], Filter.fromPredicate(Schema.is(Callable)));
    const fields = Array.map(properties ?? [], (each) => Declaration.Field.make({ name: each.name, type: nonEmpty(each.dataType), static: each.propKind, async: each.async, readonly: each.propType }));
    const methodDeclarations = Array.map(callable, (each) => {
        const parameters = Array.map(each.params, (argument, index) => Declaration.Parameter.make({ name: argument.name ?? `arguments[${index}]`, type: nonEmpty(argument.dataType), optional: argument.optional }));
        return Declaration.Method.make({ name: each.name, type: nonEmpty(each.dataType), static: each.propKind, async: each.async, parameters });
    });
    return [name, Declaration.cases.Class.make({ name, parents: [], constructible: Array.isReadonlyArrayNonEmpty(constructors), fields, methods: methodDeclarations })] as const;
};
const readManifest = (text: string) => Effect.map(Schema.decodeEffect(Manifest)(text), (entries) => Declaration.catalogOf(Record.fromIterableWith(entries, entry)));
const readInstalledManifest = Effect.fnUntraced(function* (bundle: URL) {
    const [files, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    return yield* readManifest(yield* files.readFileString(yield* path.fromFileUrl(new URL('Contents/Resources/json/ScriptingAPIManifest.json', bundle))));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readInstalledManifest, readManifest };
