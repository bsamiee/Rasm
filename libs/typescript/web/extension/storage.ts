import { Array, Effect, Queue, Record, Schema, Stream } from 'effect';
import { ExtensionError } from '#/errors';
import { listen } from '#/listen';

// --- [TYPES] ---------------------------------------------------------------------------

class ExtensionStorage<S extends Schema.Struct<Record.ReadonlyRecord<string, Schema.Top & Record<'DecodingServices' | 'EncodingServices', never>>>> {
    readonly #area: chrome.storage.AreaName;
    readonly #fields: S['fields'];
    readonly #codecs;
    readonly #join;

    constructor({ area, schema }: { readonly area: chrome.storage.AreaName; readonly schema: S }) {
        this.#area = area;
        this.#fields = schema.fields;
        this.#codecs = Record.map(schema.fields, (field, key) => Schema.toCodecJson(Schema.Struct({ [key]: field })));
        this.#join = Schema.decodeUnknownEffect(Schema.toType(schema));
    }

    get get() {
        return ExtensionError.call(`storage.${this.#area} get`, () => browser.storage[this.#area].get(Record.keys(this.#codecs)), { _tag: 'Unreadable' }).pipe(
            Effect.flatMap((storedItems) =>
                Effect.forEach(Record.values(this.#codecs), (codec) =>
                    Schema.decodeUnknownEffect(codec)(storedItems).pipe(
                        Effect.tapError((error) => Effect.logWarning('Read past a refused item').pipe(Effect.annotateLogs({ area: this.#area, error }))),
                        Effect.catch(() => Schema.decodeEffect(codec)({})),
                    ),
                ),
            ),
            Effect.flatMap((items) => this.#join(Record.fromEntries(Array.flatMap(items, Record.toEntries)))),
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

    remove(names: readonly (keyof S['fields'] & string)[] = Record.keys(this.#codecs)) {
        return ExtensionError.call(`storage.${this.#area} remove`, () => browser.storage[this.#area].remove([...names]));
    }

    #follow(start: (queue: Queue.Enqueue<void>) => Effect.Effect<unknown>) {
        return Stream.callback<void>(
            (queue) =>
                Effect.andThen(
                    listen(browser.storage[this.#area].onChanged, (changes) => (Record.keys(this.#codecs).some((key) => key in changes) ? Queue.offer(queue, undefined) : Effect.void)),
                    start(queue),
                ),
            { bufferSize: 1, strategy: 'sliding' },
        ).pipe(Stream.mapEffect(() => this.get));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtensionStorage };
