import { Clock, Duration, Effect, Layer, Option, pipe, Record, Schema } from 'effect';
import { Cookies, type HttpServerRequest } from 'effect/http';
import { KeyValueStore } from 'effect/persistence';
import { Atom } from 'effect/reactivity';
import { UiAtom } from 'effect/ui';
import { Html, HtmlHead } from 'effect/ui/html';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NAME = 'Appearance';
const SYSTEM = 'light dark' as const;

// --- [MODELS] --------------------------------------------------------------------------

const Preference = Schema.Literals(['light', 'dark', SYSTEM]);

const decodeStored = Schema.decodeUnknownOption(Preference.pipe(Schema.toCodecJson, Schema.fromJsonString));

// --- [SERVICES] ------------------------------------------------------------------------

const failed = (fields: { readonly method: string; readonly key?: string }) => (cause: unknown) => new KeyValueStore.KeyValueStoreError({ ...fields, message: `cookie ${fields.method}`, cause });

const remove = (key: string) => Effect.tryPromise({ try: () => cookieStore.delete(key), catch: failed({ method: 'remove', key }) });

const cookies = Layer.effect(
    KeyValueStore.KeyValueStore,
    Effect.suspend(() => Effect.fromNullishOr(globalThis.document)).pipe(
        Effect.map((document) => {
            const jar = (method: string) => Effect.try({ try: () => Cookies.parseHeader(document.cookie), catch: failed({ method }) });
            const keys = Effect.map(jar('keys'), Record.keys);
            return KeyValueStore.makeStringOnly({
                get: (key) => Effect.map(jar('get'), (held) => Option.getOrUndefined(Record.get(held, key))),
                set: (key, value) =>
                    Effect.all([Cookies.makeCookie(key, value).pipe(Effect.fromResult, Effect.mapError(failed({ method: 'set', key }))), Clock.currentTimeMillis]).pipe(
                        Effect.flatMap(([{ name, valueEncoded }, now]) => Effect.tryPromise({ try: () => cookieStore.set({ name, value: valueEncoded, expires: now + Duration.toMillis(Duration.days(400)), sameSite: 'lax' }), catch: failed({ method: 'set', key }) })),
                    ),
                remove,
                clear: Effect.flatMap(keys, (names) => Effect.forEach(names, remove, { discard: true })),
                size: Effect.map(keys, (names) => names.length),
                keys,
            });
        }),
    ),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const Scheme = Html.component({
    name: 'AppearanceScheme',
    props: Schema.Struct({ preference: Preference }),
    model: Schema.Null,
    message: Schema.Never,
}).make({
    init: () => null,
    update: ($) => $.model,
    parts: () => ({}),
    head: ({ props }) => [HtmlHead.style(`:root { color-scheme: ${props.preference}; }`)],
});

const fromStore = <E>(store: Layer.Layer<KeyValueStore.KeyValueStore, E>) => {
    const atom = UiAtom.share(Atom.kvs({ runtime: Atom.runtime(store), key: NAME, schema: Preference, defaultValue: () => SYSTEM }), { name: NAME, schema: Preference });
    return {
        atom,
        initial: ({ cookies: held }: Pick<HttpServerRequest.HttpServerRequest, 'cookies'>) =>
            Atom.initialValue(
                atom.atom,
                pipe(
                    Record.get(held, NAME),
                    Option.flatMap(decodeStored),
                    Option.getOrElse(() => SYSTEM),
                ),
            ),
        Root: Html.component({
            name: NAME,
            model: Schema.Null,
            message: Schema.Never,
            slots: ['content'],
            reads: { preference: atom },
        }).make({
            init: () => null,
            update: ($) => $.model,
            view: (h) => Scheme(h, { props: { preference: h.reads.preference }, view: () => h.slots.content }),
        }),
    } as const;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const { atom, initial, Root } = fromStore(cookies);

const Appearance = { Preference, cookies, fromStore, atom, initial, Root } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Appearance };
