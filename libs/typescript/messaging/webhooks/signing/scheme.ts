import { HttpError } from '@rasm/http/errors';
import { bodyBytes } from '@rasm/http/message/body-bytes';
import { Array, Bytes, Cause, Data, DateTime, Duration, Effect, Function, Option, Predicate, Record, Redacted, Result, Schema, SchemaTransformation, String } from 'effect';
import { type CryptoError, Digest, Mac, SecureRandom, Signature } from 'effect/crypto';
import { Base64, type EncodingError, Hex } from 'effect/encoding';
import { Headers, HttpClientRequest, HttpServerRequest } from 'effect/http';
import { SigningKey } from '#/signing/key';
import type { SignatureScheme } from '#/signing/signature-scheme';

// --- [VALUES] --------------------------------------------------------------------------

const encoder = new TextEncoder();
const textEncoding: ByteEncoding = { encode: (bytes) => new TextDecoder().decode(bytes), decode: (text) => Result.succeed(encoder.encode(text)) };
const keyPrefixes = { shared: 'whsec_', private: 'whsk_', public: 'whpk_' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Secret = Redacted.Redacted<string>;
type Ed25519Key = Signature.PrivateKey<Signature.Ed25519> | Signature.PublicKey<Signature.Ed25519>;
interface ByteEncoding {
    readonly encode: (bytes: Uint8Array) => string;
    readonly decode: (text: string) => Result.Result<Uint8Array, EncodingError.EncodingError>;
}
interface Signed {
    readonly nonce: string | undefined;
    readonly issued: Option.Option<DateTime.Utc>;
    readonly content: Uint8Array;
    readonly signatures: readonly { readonly label: string | undefined; readonly bytes: Uint8Array }[];
    readonly credentialInUrl: boolean;
}
interface Layout {
    readonly signatureHeader: string;
    readonly entries?: { readonly separator?: string | undefined; readonly valueSeparator: string } | undefined;
    readonly id?: { readonly header: string; readonly signed?: boolean | undefined } | undefined;
    readonly timestamp?: { readonly header: string } | { readonly entry: string } | undefined;
    readonly content?: { readonly separator?: string | undefined; readonly prefix?: string | undefined } | undefined;
    readonly encoding: ByteEncoding;
    readonly queryParam?: string | undefined;
}
interface SignatureOptions extends Pick<Layout, 'id' | 'timestamp' | 'content'> {
    readonly label?: string | undefined;
    readonly separator?: string | undefined;
    readonly encoding?: ByteEncoding | undefined;
}

class Scheme<in K, out R> extends Data.Class<Layout & { readonly loadKey: (secret: K) => Effect.Effect<SigningKey, CryptoError.CryptoError, R> }> {
    // --- [CONVENTIONS]

    static readonly prefixed = (prefix: string) =>
        new Scheme({ signatureHeader: `${prefix}-signature`, entries: { separator: ' ', valueSeparator: ',' }, id: { header: `${prefix}-id`, signed: true }, timestamp: { header: `${prefix}-timestamp` }, encoding: Base64, loadKey: (secret: Secret | Mac.Key | Ed25519Key) => loadStandardKey(secret) });

    static readonly standard = Scheme.prefixed('webhook');

    static readonly standardAsymmetric = (endpointId: string) => {
        const id = Result.getOrThrow(
            Result.liftPredicate(
                endpointId,
                (text) => /^[^.]+$/v.test(text),
                () => new Cause.IllegalArgumentError('endpointId must not be empty or contain "."'),
            ),
        );
        return new Scheme({
            ...Scheme.standard,
            content: { prefix: id },
            loadKey: Effect.fnUntraced(function* (secret: Secret | Ed25519Key) {
                const held = Redacted.isRedacted(secret) ? yield* decodeStandardKey(Redacted.value(secret)) : secret;
                const [digest, signer] = yield* Effect.all([Digest.Digest, Signature.Signature]);
                const ed25519 = Mac.isKey(held) ? yield* SigningKey.invalid(`expected ${keyPrefixes.private} private or ${keyPrefixes.public} public key, received shared secret`) : held;
                const publicKey = Signature.isPrivateKey(ed25519) ? yield* signer.publicKeyOf(ed25519) : ed25519;
                const loaded = yield* SigningKey.ed25519('v2a', ed25519, (content) => digest.digest(Digest.sha256, content));
                return yield* loaded.challengedBy(Effect.map(Signature.toBytes(publicKey), (bytes) => Bytes.concat([bytes, encoder.encode(`.${id}`)])));
            }),
        });
    };

    static readonly hmac = (signatureHeader: string, { algorithm = Mac.hmacSha256, label = '', separator = ',', encoding = Hex, ...parts }: SignatureOptions & { readonly algorithm?: Mac.Algorithm | undefined } = {}) =>
        new Scheme({ ...parts, signatureHeader, entries: label === '' ? undefined : { separator, valueSeparator: '=' }, encoding, loadKey: (secret: Secret | Mac.Key) => Effect.flatMap(SigningKey.macKey(algorithm, secret), (key) => SigningKey.mac(label, key)) });

    static readonly ed25519 = (signatureHeader: string, { label = '', encoding = Hex, ...options }: SignatureOptions = {}) =>
        new Scheme({
            ...Scheme.hmac(signatureHeader, { ...options, label, encoding }),
            loadKey: (secret: Secret | Ed25519Key) => Effect.flatMap(Redacted.isRedacted(secret) ? Effect.flatMap(decodeWith(encoding, Redacted.value(secret)), (bytes) => Signature.publicKey(Signature.ed25519, bytes)) : Effect.succeed(secret), (key) => SigningKey.ed25519(label, key)),
        });

    static readonly token = (signatureHeader: string, { label = '', ...parts }: Pick<Layout, 'id' | 'queryParam'> & { readonly label?: string | undefined } = {}) =>
        new Scheme({ ...parts, signatureHeader, entries: label === '' ? undefined : { valueSeparator: ' ' }, encoding: textEncoding, loadKey: (secret: Secret) => loadToken(label, secret) });

    static readonly bearer = Scheme.token('authorization', { label: 'Bearer', queryParam: 'access_token' });

    static readonly firstOf = <Key, Services>(...choices: Array.NonEmptyReadonlyArray<{ readonly scheme: Scheme<Key, Services>; readonly holds?: ((secret: Key) => boolean) | undefined }>): SignatureScheme<Key, Services> => {
        const loadEach = <A>(secrets: Array.NonEmptyReadonlyArray<Key>, load: (scheme: Scheme<Key, Services>, own: Array.NonEmptyReadonlyArray<Key>) => Effect.Effect<A, CryptoError.CryptoError, Services>) =>
            Effect.forEach(choices, ({ scheme, holds = Function.constTrue }) => Array.match(secrets.filter(holds), { onEmpty: () => Effect.succeed([]), onNonEmpty: (own) => Effect.map(load(scheme, own), (loaded) => [{ scheme, loaded }]) })).pipe(
                Effect.map(Array.flatten),
                Effect.filterOrFail(Array.isArrayNonEmpty, () => SigningKey.invalid('no scheme takes any of the secrets')),
            );
        return {
            loadSigner: (secrets) =>
                Effect.map(
                    loadEach(secrets, (scheme, own) => scheme.loadSigner(own)),
                    (signers) => ({
                        sign: (request, options) =>
                            Effect.reduce(
                                signers,
                                () => request,
                                (signed, { loaded }) => loaded.sign(signed, options),
                            ),
                        verifyChallenge: signers.map(({ loaded }) => loaded.verifyChallenge).find(Predicate.isNotUndefined),
                    }),
                ),
            loadVerifier: (secrets) =>
                Effect.map(
                    loadEach(secrets, (scheme, own) => scheme.loadVerifier(own)),
                    (verifiers) => ({ verify: (request, options) => (verifiers.find(({ scheme }) => request.headers[scheme.signatureHeader] !== undefined) ?? verifiers[0]).loaded.verify(request, options), answerChallenge: verifiers.map(({ loaded }) => loaded.answerChallenge).find(Predicate.isNotUndefined) }),
                ),
        };
    };

    // --- [KEYS]

    static readonly generateSecret = Effect.fn('Scheme.generateSecret')(function* () {
        const random = yield* SecureRandom.SecureRandom;
        return Redacted.make(`${keyPrefixes.shared}${Base64.encode(yield* random.randomBytes(32))}`);
    });

    static readonly generateKeyPair = Effect.fn('Scheme.generateKeyPair')(function* () {
        const { privateKey, publicKey } = yield* Signature.Signature.use((signer) => signer.generateKeyPair(Signature.ed25519));
        const [seed, point] = yield* Effect.all([Signature.toBytes(privateKey), Signature.toBytes(publicKey)]);
        return { privateKey: Redacted.make(`${keyPrefixes.private}${Base64.encode(seed)}`), publicKey: `${keyPrefixes.public}${Base64.encode(point)}` };
    });

    // --- [SIGNING]

    static readonly EpochSeconds = Schema.Natural.pipe(Schema.decodeTo(Schema.DateTimeUtcFromMillis, SchemaTransformation.transform({ decode: (seconds) => seconds * 1000, encode: (millis) => Math.floor(millis / 1000) })));

    loadSigner(secrets: Array.NonEmptyReadonlyArray<K | SigningKey>) {
        return Effect.gen({ self: this }, function* () {
            const keys = yield* Effect.forEach(secrets, (secret) => Effect.flatMap(this.#load(secret), ({ sign, ...key }) => (sign === undefined ? SigningKey.invalid('expected shared secret or private key, received public key') : Effect.succeed({ ...key, sign }))));
            const answers = keys.flatMap(({ answerChallenge }) => Array.fromNullishOr(answerChallenge));
            return {
                sign: Effect.fnUntraced({ self: this }, function* (request: HttpClientRequest.HttpClientRequest, { nonce }: { readonly nonce: string }) {
                    const [now, body] = yield* Effect.all([DateTime.now, bodyBytes(request.body)]);
                    const stamp = `${DateTime.toEpochSeconds(now)}`;
                    const content = this.#signedContent(nonce, stamp, body);
                    const signatures = yield* Effect.forEach(keys, ({ label, sign }) => Effect.map(sign(content), (bytes) => ({ label, value: this.encoding.encode(bytes) })));
                    const { id, timestamp } = this;
                    return HttpClientRequest.setHeaders(request, {
                        ...(id && { [id.header]: nonce }),
                        ...(timestamp !== undefined && 'header' in timestamp && { [timestamp.header]: stamp }),
                        [this.signatureHeader]: this.#write([...(timestamp !== undefined && 'entry' in timestamp ? [{ label: timestamp.entry, value: stamp }] : []), ...signatures]),
                    });
                }),
                verifyChallenge: Array.isReadonlyArrayNonEmpty(answers)
                    ? (challenge: string, answer: string) =>
                          Effect.map(
                              Effect.forEach(answers, (derive) => derive(challenge)),
                              (expected) => expected.some((candidate) => Mac.timingSafeEqual(encoder.encode(answer), encoder.encode(candidate))),
                          )
                    : undefined,
            };
        });
    }

    loadVerifier(secrets: Array.NonEmptyReadonlyArray<K | SigningKey>) {
        return Effect.map(
            Effect.forEach(secrets, (secret) => this.#load(secret)),
            (keys) => ({
                verify: Effect.fnUntraced({ self: this }, function* (request: HttpServerRequest.HttpServerRequest, { tolerance = Duration.minutes(5) }: { readonly tolerance?: Duration.Duration | undefined } = {}) {
                    const { signatureHeader } = this;
                    const body = new Uint8Array(yield* request.arrayBuffer);
                    const { nonce, issued, content, signatures, credentialInUrl } = yield* Effect.fromResult(Option.match(Headers.get(request.headers, signatureHeader), { onSome: (header) => this.#read(request.headers, header, body), onNone: () => this.#readUrl(request, body) }));
                    const isSigner = Effect.fnUntraced(function* (key: SigningKey) {
                        const matches = yield* key.check(content);
                        const own = signatures.filter(({ label }) => label === undefined || label === key.label.toLowerCase());
                        return Option.isSome(yield* Effect.findFirst(own, ({ bytes }) => matches(bytes)));
                    });
                    yield* Effect.flatMap(
                        Effect.findFirst(keys, isSigner),
                        Effect.fromOption(() => HttpError.of({ _tag: 'Mismatch' }, signatureHeader)),
                    );
                    yield* HttpError.rejectStale(signatureHeader, tolerance, { issued });
                    return { parameters: { nonce }, unsignedId: this.id === undefined || this.id.signed === true ? undefined : request.headers[this.id.header], credentialInUrl };
                }),
                answerChallenge: keys.find(({ answerChallenge }) => answerChallenge !== undefined)?.answerChallenge,
            }),
        );
    }

    #load(secret: K | SigningKey): Effect.Effect<SigningKey, CryptoError.CryptoError, R> {
        return secret instanceof SigningKey ? Effect.succeed(secret) : this.loadKey(secret);
    }

    // --- [HEADERS]

    #signedContent(id: string, stamp: string, body: Uint8Array): Uint8Array {
        const { separator = '.', prefix } = this.content ?? {};
        const parts = [...Array.fromNullishOr(prefix), ...(this.id?.signed === true ? [id] : []), ...(this.timestamp === undefined ? [] : [stamp])];
        return Bytes.concat([encoder.encode(parts.map((part) => `${part}${separator}`).join('')), body]);
    }

    #write(entries: readonly { readonly label: string; readonly value: string }[]): string {
        const { separator, valueSeparator } = this.entries ?? {};
        const written = entries.map(({ label, value }) => (valueSeparator === undefined ? value : `${label}${valueSeparator}${value}`));
        return separator === undefined ? (written[0] ?? '') : written.join(separator);
    }

    #entries(header: string): readonly { readonly label: string | undefined; readonly value: string }[] {
        const { separator, valueSeparator } = this.entries ?? {};
        return valueSeparator === undefined
            ? [{ label: undefined, value: header }]
            : Array.filterMap(separator === undefined ? [header] : header.split(separator), (entry) => {
                  const split = entry.indexOf(valueSeparator);
                  return split === -1 ? Result.failVoid : Result.succeed({ label: entry.slice(0, split).trim().toLowerCase(), value: entry.slice(split + valueSeparator.length).trim() });
              });
    }

    #read(headers: Headers.Headers, header: string, body: Uint8Array): Result.Result<Signed, HttpError> {
        return Result.gen(this, function* () {
            const entries = this.#entries(header);
            const required = (subject: string, text: string | undefined) =>
                Result.liftPredicate(
                    text,
                    (held): held is string => held !== undefined && held !== '',
                    () => HttpError.of({ _tag: 'Unsigned' }, subject),
                );
            const nonce = yield* this.id?.signed === true ? required(this.id.header, headers[this.id.header]) : Result.succeed(undefined);
            const stamp = yield* Result.transposeMapOption(Option.fromUndefinedOr(this.timestamp), (field) => {
                const [subject, text] = 'header' in field ? [field.header, headers[field.header]] : [this.signatureHeader, entries.findLast(({ label }) => label === field.entry.toLowerCase())?.value];
                return Result.flatMap(required(subject, text), (held) => Result.mapBoth(decodeEpochSeconds(held), { onSuccess: (at) => ({ text: held, at }), onFailure: () => HttpError.of({ _tag: 'Unsigned' }, subject) }));
            });
            const signatures = Array.filterMap(entries, ({ label, value }) => (value === '' ? Result.failVoid : Result.mapBoth(this.encoding.decode(value), { onSuccess: (bytes) => ({ label, bytes }), onFailure: Function.constVoid })));
            const content = this.#signedContent(nonce ?? '', Option.match(stamp, { onNone: () => '', onSome: ({ text }) => text }), body);
            return { nonce, issued: Option.map(stamp, ({ at }) => at), content, signatures, credentialInUrl: false };
        });
    }

    #readUrl(request: HttpServerRequest.HttpServerRequest, body: Uint8Array): Result.Result<Signed, HttpError> {
        return HttpServerRequest.toURL(request).pipe(
            Option.flatMapNullishOr(({ searchParams }) => (this.queryParam === undefined ? null : searchParams.get(this.queryParam))),
            Option.filter(String.isNonEmpty),
            Option.map((credential) => ({ nonce: undefined, issued: Option.none(), content: body, signatures: [{ label: undefined, bytes: encoder.encode(credential) }], credentialInUrl: true })),
            Result.fromOption(() => HttpError.of({ _tag: 'Unsigned' }, this.signatureHeader)),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEpochSeconds = Schema.decodeResult(Schema.FiniteFromString.pipe(Schema.decodeTo(Scheme.EpochSeconds)));

const decodeWith = (encoding: ByteEncoding, text: string) => Effect.mapError(Effect.fromResult(encoding.decode(text)), (cause) => SigningKey.invalid('key text is malformed', cause));

const decodeStandardKey = (text: string): Effect.Effect<Mac.Key | Ed25519Key, CryptoError.CryptoError> => {
    const [kind, prefix] = Option.getOrElse(
        Record.findFirst(keyPrefixes, (candidate) => text.startsWith(candidate)),
        () => ['shared', ''] as const,
    );
    return Effect.flatMap(decodeWith(Base64, text.slice(prefix.length)), (bytes): Effect.Effect<Mac.Key | Ed25519Key, CryptoError.CryptoError> =>
        ({ shared: () => Mac.key(Mac.hmacSha256, bytes), private: () => Signature.privateKey(Signature.ed25519, bytes), public: () => Signature.publicKey(Signature.ed25519, bytes) })[kind](),
    );
};

const loadStandardKey = Effect.fnUntraced(function* (secret: Secret | Mac.Key | Ed25519Key) {
    const held = Redacted.isRedacted(secret) ? yield* decodeStandardKey(Redacted.value(secret)) : secret;
    return yield* Mac.isKey(held)
        ? SigningKey.macKey(Mac.hmacSha256, held).pipe(
              Effect.flatMap((shared) => SigningKey.mac('v1', shared)),
              Effect.flatMap((loaded) => loaded.challengedBy(Mac.toBytes(held))),
          )
        : SigningKey.ed25519('v1a', held);
});

const loadToken = (label: string, secret: Secret): Effect.Effect<SigningKey, CryptoError.CryptoError> => {
    const bytes = encoder.encode(Redacted.value(secret));
    return bytes.length === 0 ? SigningKey.invalid('token must not be empty') : Effect.succeed(SigningKey.symmetric(label, () => Effect.succeed(bytes)));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Scheme };
