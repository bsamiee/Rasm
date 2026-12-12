import { Clock, Duration, Effect, Layer, Option, pipe, Record, Schema } from 'effect';
import { Cookies, type HttpServerRequest } from 'effect/http';
import { KeyValueStore } from 'effect/persistence';
import { Atom } from 'effect/reactivity';
import { UiAtom } from 'effect/ui';
import { Html, HtmlHead } from 'effect/ui/html';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NAME = 'Appearance';

const SYSTEM = 'light dark' as const;

const MAX_AGE = Duration.days(400);

// --- [MODELS] --------------------------------------------------------------------------

const Preference = Schema.Literals(['light', 'dark', SYSTEM]);

const decodeStored = Schema.decodeUnknownOption(Preference.pipe(Schema.toCodecJson, Schema.fromJsonString));

// --- [SERVICES] ------------------------------------------------------------------------

const failed = (fields: { readonly method: string; readonly key?: string }) => (cause: unknown) => new KeyValueStore.KeyValueStoreError({ ...fields, message: `cookie ${fields.method}`, cause });

const cookies = Layer.effect(
    KeyValueStore.KeyValueStore,
    Effect.suspend(() => Effect.fromNullishOr(globalThis.document)).pipe(
        Effect.map((document) => {
            const store = 'cookieStore' in globalThis ? globalThis.cookieStore : undefined;
            const jar = (method: string) => Effect.try({ try: () => Cookies.parseHeader(document.cookie), catch: failed({ method }) });
            const keys = Effect.map(jar('keys'), Record.keys);
            const remove = (key: string) =>
                store === undefined
                    ? Effect.try({
                          try: () => {
                              Reflect.set(document, 'cookie', `${encodeURIComponent(key)}=; Max-Age=0; Path=/; SameSite=Lax`);
                          },
                          catch: failed({ method: 'remove', key }),
                      })
                    : Effect.tryPromise({ try: () => store.delete(key), catch: failed({ method: 'remove', key }) });
            return KeyValueStore.makeStringOnly({
                get: (key) => Effect.map(jar('get'), (held) => Option.getOrUndefined(Record.get(held, key))),
                set: (key, value) =>
                    Effect.all([Cookies.makeCookie(key, value, { path: '/', maxAge: MAX_AGE, sameSite: 'lax' }).pipe(Effect.fromResult, Effect.mapError(failed({ method: 'set', key }))), Clock.currentTimeMillis]).pipe(
                        Effect.flatMap(([cookie, now]) =>
                            store === undefined
                                ? Effect.try({
                                      try: () => {
                                          Reflect.set(document, 'cookie', Cookies.serializeCookie(cookie));
                                      },
                                      catch: failed({ method: 'set', key }),
                                  })
                                : Effect.tryPromise({ try: () => store.set({ name: cookie.name, value: cookie.valueEncoded, expires: now + Duration.toMillis(MAX_AGE), sameSite: 'lax' }), catch: failed({ method: 'set', key }) }),
                        ),
                    ),
                remove,
                clear: Effect.flatMap(keys, (names) => Effect.forEach(names, remove, { discard: true })),
                size: Effect.map(keys, (names) => names.length),
                keys,
            });
        }),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Root = Html.component({
    name: NAME,
    props: Schema.Struct({ preference: Preference }),
    model: Schema.Null,
    message: Schema.Never,
    slots: ['content'],
}).make({
    init: () => null,
    update: ($) => $.model,
    head: ({ props }) => [HtmlHead.style(`:root { color-scheme: ${props.preference}; }`, { key: NAME })],
    view: (h) => h.slots.content,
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
        Root,
    } as const;
};

const { atom, initial } = fromStore(cookies);

const Appearance = { Preference, cookies, fromStore, atom, initial, Root } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Appearance };
