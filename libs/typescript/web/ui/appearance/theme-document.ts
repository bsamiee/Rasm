import { Array, Equal, Iterable, Option, Order, Predicate, Record, Result, Schema, String } from 'effect';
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

    static readonly parse = (text: string): Result.Result<ThemeDocument, UiError> => Result.mapError(decodeFile(text), UiError.from({ _tag: 'Unreadable' }, 'theme file'));

    static readonly fromLink = (text: string): Result.Result<ThemeDocument, UiError> => Result.mapError(decodeLink(text), UiError.from({ _tag: 'Unreadable' }, 'theme link'));

    static readonly read = (library: typeof Library.Type): { readonly documents: readonly ThemeDocument[]; readonly unreadable: Record.ReadonlyRecord<string, UiError> } => {
        const [documents, unreadable] = Record.partition(library, (value, id) => Result.mapError(decodeStored(value), UiError.from({ _tag: 'Unreadable' }, id)));
        return { documents: Record.values(documents), unreadable };
    };

    static readonly add =
        (document: ThemeDocument) =>
        (library: typeof Library.Type): typeof Library.Type =>
            putDocument(library, Record.has(library, document.id) ? copyUnderFreeId(library, document) : document);

    static readonly replace =
        (original: ThemeDocument, next: ThemeDocument) =>
        (library: typeof Library.Type): typeof Library.Type => {
            const isUnchanged = Option.exists(Record.get(library, original.id), (value) => Equal.equals(Result.getSuccess(decodeStored(value)), Option.some(original)));
            return putDocument(library, isUnchanged ? next : copyUnderFreeId(library, next));
        };

    static readonly resolveAll = (documents: readonly ThemeDocument[], site: Schema.JsonObject = {}, ids: Iterable<string> = documents.map(({ id }) => id)): ReadonlyMap<string, Result.Result<Theme, UiError>> => {
        const library = Record.fromIterableBy(documents, ({ id }) => id);
        return new Map(
            Iterable.map(
                ids,
                (id) =>
                    [
                        id,
                        collectRules(library, id).pipe(
                            Result.map(Array.reduce(site, merge)),
                            Result.flatMap((rules) => Result.mapError(Theme.read(rules), UiError.from({ _tag: 'Unreadable' }, id))),
                        ),
                    ] as const,
            ),
        );
    };

    static readonly parentsFor = (documents: readonly ThemeDocument[], document: ThemeDocument): readonly ThemeDocument[] => {
        const library = Record.fromIterableBy(documents, ({ id }) => id);
        return Array.sortWith(
            documents.filter(({ id }) => Result.isSuccess(collectRules(library, id, [document.id]))),
            ({ name }) => name,
            Order.String,
        );
    };

    toText(): string {
        return encodeFile(this);
    }

    toLink(): string {
        return encodeLink(this);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const DocumentJson = Schema.fromJsonString(ThemeDocument, { space: 2 });

const DocumentLink = Schema.StringFromBase64Url.pipe(Schema.decodeTo(Schema.fromJsonString(ThemeDocument)));

const decodeOptions = { onExcessProperty: 'error' } as const;

const decodeFile = Schema.decodeUnknownResult(DocumentJson, decodeOptions);

const encodeFile = Schema.encodeSync(DocumentJson);

const decodeLink = Schema.decodeUnknownResult(DocumentLink, decodeOptions);

const encodeLink = Schema.encodeSync(DocumentLink);

const decodeStored = Schema.decodeUnknownResult(ThemeDocument, decodeOptions);

const encodeStored = Schema.encodeSync(ThemeDocument);

const putDocument = (library: typeof Library.Type, document: ThemeDocument) => ({ ...library, [document.id]: encodeStored(document) });

const copyUnderFreeId = (library: typeof Library.Type, document: ThemeDocument) => {
    const suffix = Iterator.from(Iterable.range(2)).find((count) => !Record.has(library, `${document.id}-${count}`));
    return ThemeDocument.make({ ...document, id: `${document.id}-${suffix}`, name: `${document.name} ${suffix}` });
};

const isObject = (value: Schema.Json | undefined): value is Schema.JsonObject => Predicate.isObject(value);

const merge = (base: Schema.JsonObject, overrides: Schema.JsonObject): Schema.JsonObject => ({
    ...base,
    ...Record.map(overrides, (value, key) => {
        const inheritedValue = base[key];
        return isObject(value) && isObject(inheritedValue) ? merge(inheritedValue, value) : value;
    }),
});

const collectRules = (library: Record.ReadonlyRecord<string, ThemeDocument>, id: string, descendantIds: readonly string[] = []): Result.Result<readonly Schema.JsonObject[], UiError> =>
    Record.get(library, id).pipe(
        Result.fromOption(() => UiError.of({ _tag: 'Missing' }, id)),
        Result.filterOrFail(
            () => !descendantIds.includes(id),
            () => UiError.of({ _tag: 'Circular' }, id),
        ),
        Result.flatMap(({ parent, rules }) => (parent === undefined ? Result.succeed([rules]) : Result.map(collectRules(library, parent, [...descendantIds, id]), Array.append(rules)))),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { ThemeDocument };
