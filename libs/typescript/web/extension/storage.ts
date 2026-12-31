import { Array, Effect, Queue, Record, Schema, Stream, Struct } from 'effect';
import { ExtensionError } from '#/errors';
import { listen } from '#/listen';

// --- [TYPES] ---------------------------------------------------------------------------

class ExtensionStorage<S extends Schema.Struct<Record.ReadonlyRecord<string, Schema.Top & Record<'DecodingServices' | 'EncodingServices', never>>>> {
    readonly #area: chrome.storage.AreaName;
    readonly #names;
    readonly schema: S;
    readonly get;
    readonly set;

    constructor({ area, schema }: { readonly area: chrome.storage.AreaName; readonly schema: S }) {
        this.#area = area;
        this.schema = schema;
        this.#names = Record.keys(schema.fields);
        const encode = Schema.encodeUnknownEffect(Schema.toCodecJson(schema.mapFields(Struct.map(Schema.optionalKey))));
        this.set = (items: Partial<S['Type']>) => Effect.flatMap(encode(items), (encoded) => ExtensionError.call(`storage.${area} set`, () => browser.storage[area].set<typeof encoded>(encoded)));
        const readers = Record.collect(schema.fields, (key, field) => {
            const decode = Schema.decodeUnknownEffect(Schema.toCodecJson(Schema.Struct({ [key]: field })));
            return (items: unknown) =>
                decode(items).pipe(
                    Effect.tapError((error) => Effect.logWarning('Read past a refused item').pipe(Effect.annotateLogs({ area, error }))),
                    Effect.catch(() => decode({})),
                );
        });
        this.get = ExtensionError.call(`storage.${area} get`, () => browser.storage[area].get(this.#names), { _tag: 'Unreadable' }).pipe(
            Effect.flatMap((items) => Effect.forEach(readers, (read) => read(items))),
            Effect.map((items) => Record.fromEntries(Array.flatMap(items, Record.toEntries))),
            Effect.flatMap(Schema.decodeUnknownEffect(Schema.toType(schema))),
        );
    }

    get changes() {
        return this.#follow(() => Effect.void);
    }

    get values() {
        return this.#follow((queue) => Queue.offer(queue, undefined));
    }

    remove(names: readonly (keyof S['fields'] & string)[] = this.#names) {
        return ExtensionError.call(`storage.${this.#area} remove`, () => browser.storage[this.#area].remove([...names]));
    }

    #follow(start: (queue: Queue.Enqueue<void>) => Effect.Effect<unknown>) {
        return Stream.callback<void>(
            (queue) =>
                Effect.andThen(
                    listen(browser.storage[this.#area].onChanged, (changes) => (this.#names.some((key) => key in changes) ? Queue.offer(queue, undefined) : Effect.void)),
                    start(queue),
                ),
            { bufferSize: 1, strategy: 'sliding' },
        ).pipe(Stream.mapEffect(() => this.get));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtensionStorage };
