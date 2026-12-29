import { Array, Equal, HashSet, Iterable, Option, Order, Predicate, Record, Result, Schema, String } from 'effect';
import { UiError } from '#/errors';
import { Theme } from '#/theme';

// --- [TYPES] ---------------------------------------------------------------------------

const Library = Schema.Record(Schema.String, Schema.Json);

// --- [COMPOSITION] ---------------------------------------------------------------------

class ThemeDocument extends Schema.Class<ThemeDocument, { readonly brand: unique symbol }>('ThemeDocument')({
    version: Schema.tag(1),
    id: Schema.NonEmptyString,
    name: Schema.String.check(Schema.makeFilter(String.hasNonWhitespace, { expected: 'a name with a visible character' })),
    parent: Schema.optionalKey(Schema.NonEmptyString),
    rules: Schema.JsonObject,
}) {
    static readonly Library = Library;

    static readonly parse = (text: string): Result.Result<ThemeDocument, UiError> => Result.mapError(file.decode(text), UiError.from({ _tag: 'Unreadable' }, 'theme file'));

    static readonly fromLink = (text: string): Result.Result<ThemeDocument, UiError> => Result.mapError(link.decode(text), UiError.from({ _tag: 'Unreadable' }, 'theme link'));

    static readonly read = (library: typeof Library.Type): { readonly documents: readonly ThemeDocument[]; readonly unreadable: Record.ReadonlyRecord<string, UiError> } => {
        const [documents, unreadable] = Record.partition(library, (value, id) => Result.mapError(stored.decode(value), UiError.from({ _tag: 'Unreadable' }, id)));
        return { documents: Record.values(documents), unreadable };
    };

    static readonly add =
        (document: ThemeDocument) =>
        (library: typeof Library.Type): typeof Library.Type =>
            putDocument(library, Record.has(library, document.id) ? copyUnderFreeId(library, document) : document);

    static readonly replace =
        (original: ThemeDocument, next: ThemeDocument) =>
        (library: typeof Library.Type): typeof Library.Type => {
            const isUnchanged = Option.exists(Record.get(library, original.id), (value) => Equal.equals(Result.getSuccess(stored.decode(value)), Option.some(original)));
            return putDocument(library, isUnchanged ? next : copyUnderFreeId(library, next));
        };

    static readonly resolveAll = (documents: readonly ThemeDocument[], site: Schema.JsonObject = {}, ids: Iterable<string> = documents.map(({ id }) => id)): ReadonlyMap<string, Result.Result<Theme, UiError>> => {
        const resolve = ancestry(documents, site, merge);
        const read = (id: string) => Result.flatMap(resolve(id), (rules) => Result.mapError(Theme.read(rules), UiError.from({ _tag: 'Unreadable' }, id)));
        return new Map(Iterable.map(ids, (id) => [id, read(id)] as const));
    };

    static readonly parentsFor = (documents: readonly ThemeDocument[], document: ThemeDocument): readonly ThemeDocument[] => {
        const resolve = ancestry(documents, undefined, () => undefined, document.id);
        return Array.sortWith(
            documents.filter(({ id }) => Result.isSuccess(resolve(id))),
            ({ name }) => name,
            Order.String,
        );
    };

    toText(): string {
        return file.encode(this);
    }

    toLink(): string {
        return link.encode(this);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const codec = <I>(schema: Schema.Codec<ThemeDocument, I>) => ({ decode: Schema.decodeUnknownResult(schema, { onExcessProperty: 'error' }), encode: Schema.encodeSync(schema) });
const stored = codec(ThemeDocument);
const file = codec(Schema.fromJsonString(ThemeDocument, { space: 2 }));
const link = codec(Schema.StringFromBase64Url.pipe(Schema.decodeTo(Schema.fromJsonString(ThemeDocument))));

const putDocument = (library: typeof Library.Type, document: ThemeDocument) => ({ ...library, [document.id]: stored.encode(document) });

const copyUnderFreeId = (library: typeof Library.Type, document: ThemeDocument) => {
    const suffix = Iterator.from(Iterable.range(2)).find((count) => !Record.has(library, `${document.id}-${count}`));
    return ThemeDocument.make({ ...document, id: `${document.id}-${suffix}`, name: `${document.name} ${suffix}` });
};

const isObject = (value: Schema.Json): value is Schema.JsonObject => Predicate.isObject(value);
const merge = (base: Schema.JsonObject, overrides: Schema.JsonObject): Schema.JsonObject => Record.union(base, overrides, (before, after) => (isObject(before) && isObject(after) ? merge(before, after) : after));

const ancestry = <A>(documents: readonly ThemeDocument[], initial: A, apply: (base: A, rules: Schema.JsonObject) => A, excluded?: string) => {
    const library = Record.fromIterableBy(documents, ({ id }) => id);
    const resolved = new Map<string, Result.Result<A, UiError>>();
    const resolve = (id: string, path = HashSet.empty<string>()): Result.Result<A, UiError> =>
        resolved.get(id) ??
        Record.get(library, id).pipe(
            Result.fromOption(() => UiError.of({ _tag: 'Missing' }, id)),
            Result.filterOrFail(
                () => id !== excluded && !HashSet.has(path, id),
                () => UiError.of({ _tag: 'Circular' }, id),
            ),
            Result.flatMap(({ parent, rules }) => {
                const base = parent === undefined ? Result.succeed(initial) : resolve(parent, HashSet.add(path, id));
                return Result.flatMap(base, (value) => resolved.getOrInsertComputed(id, () => Result.succeed(apply(value, rules))));
            }),
        );
    return resolve;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ThemeDocument };
