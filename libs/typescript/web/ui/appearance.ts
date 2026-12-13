import { Array, Clock, Duration, Effect, Function, Layer, Option, pipe, Record, Result, Schema } from 'effect';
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
    Effect.suspend(() => {
        const available = 'cookieStore' in globalThis ? globalThis.cookieStore : undefined;
        const make = (operations: Omit<KeyValueStore.MakeStringOptions, 'size'>) => KeyValueStore.makeStringOnly({ ...operations, size: Effect.map(operations.keys, (names) => names.length) });
        return Option.fromNullishOr(available).pipe(
            Option.map((store) => {
                const keys = Effect.tryPromise({ try: () => store.getAll(), catch: failed({ method: 'keys' }) }).pipe(Effect.map((entries) => Array.filterMap(entries, ({ name }) => Result.fromNullishOr(name, Function.constVoid))));
                const remove = (key: string) => Effect.tryPromise({ try: () => store.delete({ name: key, path: '/' }), catch: failed({ method: 'remove', key }) });
                return make({
                    get: (key) =>
                        Effect.tryPromise({ try: () => store.get(key), catch: failed({ method: 'get', key }) }).pipe(
                            Effect.flatMap((entry) => (entry?.value === undefined ? Effect.undefined : Effect.try({ try: () => Option.getOrUndefined(Record.get(Cookies.parseHeader(`${key}=${entry.value}`), key)), catch: failed({ method: 'get', key }) }))),
                        ),
                    set: (key, value) =>
                        Effect.all([Cookies.makeCookie(key, value, { path: '/', maxAge: MAX_AGE, sameSite: 'lax' }).pipe(Effect.fromResult, Effect.mapError(failed({ method: 'set', key }))), Clock.currentTimeMillis]).pipe(
                            Effect.flatMap(([cookie, now]) =>
                                Effect.tryPromise({
                                    try: () => store.set({ name: cookie.name, value: cookie.valueEncoded, path: '/', expires: now + Duration.toMillis(MAX_AGE), sameSite: 'lax' }),
                                    catch: failed({ method: 'set', key }),
                                }),
                            ),
                        ),
                    remove,
                    clear: Effect.flatMap(keys, (names) => Effect.forEach(names, remove, { discard: true })),
                    keys,
                });
            }),
            Option.orElse(() =>
                Option.map(Option.fromNullishOr(globalThis.document), (document) => {
                    const jar = (method: string) => Effect.try({ try: () => Cookies.parseHeader(document.cookie), catch: failed({ method }) });
                    const keys = Effect.map(jar('keys'), Record.keys);
                    const unavailable = (method: string, key?: string) => Effect.fail(failed({ method, ...(key === undefined ? {} : { key }) })('CookieStore unavailable in this context'));
                    return make({
                        get: (key) => Effect.map(jar('get'), (held) => Option.getOrUndefined(Record.get(held, key))),
                        set: (key) => unavailable('set', key),
                        remove: (key) => unavailable('remove', key),
                        clear: unavailable('clear'),
                        keys,
                    });
                }),
            ),
            Effect.fromOption,
        );
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const fromCookies = ({ cookies: held }: Pick<HttpServerRequest.HttpServerRequest, 'cookies'>): typeof Preference.Type =>
    pipe(
        Record.get(held, NAME),
        Option.flatMap(decodeStored),
        Option.getOrElse(() => SYSTEM),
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
        initial: (preference: typeof Preference.Type = SYSTEM) => Atom.initialValue(atom.atom, preference),
        Root,
    } as const;
};

const { atom, initial } = fromStore(cookies);

const Appearance = {
    Preference,
    cookies,
    fromCookies,
    fromStore,
    atom,
    initial: (request: Pick<HttpServerRequest.HttpServerRequest, 'cookies'>) => initial(fromCookies(request)),
    Root,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Appearance };
