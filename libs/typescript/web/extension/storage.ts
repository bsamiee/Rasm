import { Array, Effect, Queue, Record, Schema, Stream } from 'effect';
import { ExtensionError } from '#/errors';
import { listen } from '#/listen';

// --- [TYPES] ---------------------------------------------------------------------------

class ExtensionStorage<S extends Schema.Struct<Record.ReadonlyRecord<string, Schema.Top & Record<'DecodingServices' | 'EncodingServices', never>>>> {
    readonly #area: chrome.storage.AreaName;
    readonly #fields: S['fields'];
    readonly #names;
    readonly get;

    constructor({ area, schema }: { readonly area: chrome.storage.AreaName; readonly schema: S }) {
        this.#area = area;
        this.#fields = schema.fields;
        this.#names = Record.keys(schema.fields);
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

    set(items: Partial<S['Type']>) {
        return Effect.flatMap(Schema.encodeUnknownEffect(Schema.toCodecJson(Schema.Struct(Record.filter(this.#fields, (_, key) => key in items))))(items), (encodedItems) => ExtensionError.call(`storage.${this.#area} set`, () => browser.storage[this.#area].set<typeof encodedItems>(encodedItems)));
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
