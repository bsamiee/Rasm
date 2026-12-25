import { Effect, Predicate, Queue, Record, Schema, SchemaIssue, Stream, Struct } from 'effect';
import { ExtensionError } from '#/errors';
import { listen } from '#/listen';

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatIssue = SchemaIssue.makeFormatterStandardSchemaV1();

const openStorage = <S extends Schema.Struct<Record.ReadonlyRecord<string, Schema.Top & Record<'DecodingServices' | 'EncodingServices', never>>>>(area: chrome.storage.AreaName, schema: S) => {
    const fields: S['fields'] = schema.fields;
    const keys = Object.keys(fields);
    const codec = Schema.toCodecJson(schema);
    const decode = Schema.decodeUnknownEffect(codec, { errors: 'all' });
    const get = ExtensionError.call(`storage.${area} get`, () => browser.storage[area].get(keys), { _tag: 'Unreadable' }).pipe(
        Effect.flatMap((items) =>
            decode(items).pipe(
                Effect.tapError((error) => Effect.logWarning('Read past refused items').pipe(Effect.annotateLogs({ area, error }))),
                Effect.catch(({ issue }) =>
                    decode(
                        Struct.omit(
                            items,
                            formatIssue(issue).issues.flatMap(({ path = [] }) => path.slice(0, 1).filter(Predicate.isString)),
                        ),
                    ),
                ),
            ),
        ),
    );
    return {
        get,
        set: (items: Partial<S['Type']>) =>
            Effect.flatMap(Schema.encodeUnknownEffect(Schema.toCodecJson(Schema.Struct(Record.filter(fields, (_, key) => key in items))))(items), (encoded) => ExtensionError.call(`storage.${area} set`, () => browser.storage[area].set<typeof encoded>(encoded))),
        remove: (removed: readonly (keyof S['fields'] & string)[] = keys) => ExtensionError.call(`storage.${area} remove`, () => browser.storage[area].remove([...removed])),
        changes: Stream.callback<void>((queue) => listen(browser.storage[area].onChanged, (changes) => (keys.some((key) => key in changes) ? Queue.offer(queue, undefined) : Effect.void)), { bufferSize: 1, strategy: 'sliding' }).pipe(Stream.mapEffect(() => get)),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { openStorage };
