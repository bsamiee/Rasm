import { Array, Duration, Effect, type Layer, Option, Record, Result, Schema } from 'effect';
import { Cookies, type HttpServerRequest } from 'effect/http';
import { KeyValueStore } from 'effect/persistence';
import { AsyncResult, Atom } from 'effect/reactivity';
import { UiAtom } from 'effect/ui';
import { UiError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const maxAge = Duration.days(400);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readCookies = (): Readonly<Record<string, string>> => Result.try(() => Cookies.parseHeader(document.cookie)).pipe(Result.getOrElse(Record.empty));

const writeCookie = (name: string, text: string) => {
    const refuse = UiError.from({ _tag: 'Refused' }, name);
    return Result.try({
        try: () => {
            document.cookie = Cookies.serializeCookie(Cookies.makeCookieUnsafe(name, text, { path: '/', maxAge, sameSite: 'lax' }));
            return readCookies()[name];
        },
        catch: refuse,
    }).pipe(
        Result.filterOrFail(
            (value) => value === text,
            () => refuse(),
        ),
        Result.getFailure,
    );
};

const channelOf = (name: string) => Array.fromNullishOr('document' in globalThis && 'BroadcastChannel' in globalThis ? new BroadcastChannel(name) : undefined);

const notifyWindows = (name: string) =>
    channelOf(name).forEach((channel) => {
        channel.postMessage(null);
        channel.close();
    });

const withLock =
    (name: string) =>
    <A, E, R>(effect: Effect.Effect<A, E, R>) =>
        'navigator' in globalThis && 'locks' in navigator ? Effect.flatMap(Effect.context<R>(), (context) => Effect.flatten(Effect.promise((signal) => navigator.locks.request(name, { signal }, () => Effect.runPromiseExit(Effect.provideContext(effect, context)))))) : effect;

// --- [COMPOSITION] ---------------------------------------------------------------------

const cookies = Atom.writable(readCookies, (context, current: Readonly<Record<string, string>>) => context.setSelf(current)).pipe(Atom.keepAlive);

const refusal = Atom.make(Option.none<UiError>()).pipe(Atom.keepAlive);

const syncWindows = (name: string, source: Atom.Atom<unknown>) =>
    Atom.make((get) =>
        channelOf(name).forEach((channel) => {
            channel.addEventListener('message', () => get.refresh(source));
            get.addFinalizer(() => channel.close());
        }),
    );

const cookiePreference = <A, I>(name: string, schema: Schema.Codec<A, I>, initial: A) => {
    const codec = schema.pipe(Schema.toCodecJson, Schema.fromJsonString);
    const decode = Schema.decodeUnknownOption(codec);
    const encode = Schema.encodeSync(codec);
    const decodeCookie = (current: Readonly<Record<string, string>>) =>
        Record.get(current, name).pipe(
            Option.flatMap(decode),
            Option.getOrElse(() => initial),
        );
    return {
        source: cookies,
        value: Atom.writable(
            (get) => decodeCookie(get(cookies)),
            (context, update: (current: A) => A) => {
                const sessionCookies = context.get(cookies);
                const isRefused = Option.exists(context.get(refusal), ({ subject }) => subject === name);
                const latest = isRefused ? sessionCookies : { ...sessionCookies, ...readCookies() };
                const text = encode(update(decodeCookie(latest)));
                context.set(cookies, { ...latest, [name]: text });
                context.set(refusal, writeCookie(name, text));
                notifyWindows(name);
            },
        ),
    };
};

const storedPreference = <A, I>(name: string, schema: Schema.Codec<A, I>, initial: A, store: Layer.Layer<KeyValueStore.KeyValueStore>) => {
    const runtime = Atom.runtime(store);
    const schemaStore = Effect.map(KeyValueStore.KeyValueStore, KeyValueStore.toSchemaStore(schema));
    const source = runtime.atom(Effect.flatMap(schemaStore, (entries) => entries.get(name))).pipe(Atom.keepAlive);
    const save = runtime
        .fn(
            (update: (current: A) => A, get) =>
                schemaStore.pipe(
                    Effect.flatMap((entries) => Effect.flatMap(entries.get(name), (current) => entries.set(name, update(Option.getOrElse(current, () => initial))))),
                    withLock(name),
                    Effect.mapError((cause) => UiError.of({ _tag: Schema.isSchemaError(cause) ? 'Unreadable' : 'Refused' }, name, cause)),
                    Effect.result,
                    Effect.tap((result) =>
                        Effect.sync(() => {
                            get.set(refusal, Result.getFailure(result));
                            get.refresh(source);
                            notifyWindows(name);
                        }),
                    ),
                ),
            { concurrent: true },
        )
        .pipe(Atom.keepAlive);
    const storedValue = Atom.make((get) =>
        AsyncResult.value(get(source)).pipe(
            Option.flatten,
            Option.getOrElse(() => initial),
        ),
    );
    const value: Atom.Writable<A, (current: A) => A> = Atom.writable(
        (get) => get(storedValue),
        (context, update) => {
            context.setSelf(update(context.get(value)));
            context.set(save, update);
        },
    );
    return { source, value };
};

const Preference = {
    refusal: UiAtom.share(refusal, { name: 'PreferenceRefusal' }),
    initial: (request: Pick<HttpServerRequest.HttpServerRequest, 'cookies'>) => Atom.initialValue(cookies, request.cookies),
    of: <const Name extends string, A, I>(name: Name, { schema, initial, store, sync = false }: { readonly schema: Schema.Codec<A, I>; readonly initial: NoInfer<A>; readonly store?: Layer.Layer<KeyValueStore.KeyValueStore>; readonly sync?: boolean }) => {
        const { source, value } = store === undefined ? cookiePreference(name, schema, initial) : storedPreference(name, schema, initial, store);
        const subscriptions = sync ? [syncWindows(name, source)] : [];
        const preference = Atom.writable(
            (get) => {
                subscriptions.forEach((subscription) => get.mount(subscription));
                return get(value);
            },
            (context, update: (current: A) => A) => context.set(value, update),
        );
        return UiAtom.share(preference, { name, schema });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Preference };
