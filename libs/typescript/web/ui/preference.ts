import { Duration, Option, Record, Result, Schema } from 'effect';
import { Cookies, type HttpServerRequest } from 'effect/http';
import { Atom } from 'effect/reactivity';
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
        Result.filterOrFail((held) => held === text, () => refuse()),
        Result.getFailure,
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const cookies = Atom.writable(readCookies, (context, held: Readonly<Record<string, string>>) => context.setSelf(held)).pipe(Atom.keepAlive);

const refusal = Atom.make(Option.none<UiError>()).pipe(Atom.keepAlive);

const Preference = {
    refusal: UiAtom.share(refusal, { name: 'PreferenceRefusal' }),
    initial: ({ cookies: held }: Pick<HttpServerRequest.HttpServerRequest, 'cookies'>) => Atom.initialValue(cookies, held),
    of: <const Name extends string, A, I>(name: Name, { schema, initial }: { readonly schema: Schema.Codec<A, I>; readonly initial: NoInfer<A> }) => {
        const codec = schema.pipe(Schema.toCodecJson, Schema.fromJsonString);
        const decode = Schema.decodeUnknownOption(codec);
        const encode = Schema.encodeSync(codec);
        const preference = Atom.writable(
            (get) =>
                Record.get(get(cookies), name).pipe(
                    Option.flatMap(decode),
                    Option.getOrElse(() => initial),
                ),
            (context, value: A) => {
                const text = encode(value);
                context.set(cookies, { ...context.get(cookies), [name]: text });
                context.set(refusal, writeCookie(name, text));
            },
        );
        return UiAtom.share(preference, { name, schema });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Preference };
