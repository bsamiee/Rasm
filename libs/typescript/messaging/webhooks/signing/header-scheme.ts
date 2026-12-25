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
const KEY_PREFIXES = { shared: 'whsec_', private: 'whsk_', public: 'whpk_' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Secret = Redacted.Redacted<string>;
type Ed25519Key = Signature.PrivateKey<Signature.Ed25519> | Signature.PublicKey<Signature.Ed25519>;
interface ByteEncoding {
    readonly encode: (bytes: Uint8Array) => string;
    readonly decode: (text: string) => Result.Result<Uint8Array, EncodingError.EncodingError>;
}
interface ReceivedSignature {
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

class HeaderScheme<in K, out R> extends Data.Class<Layout & { readonly loadKey: (secret: K) => Effect.Effect<SigningKey, CryptoError.CryptoError, R> }> {
    // --- [CONVENTIONS]

    static readonly standardWithPrefix = (prefix: string) =>
        new HeaderScheme({ signatureHeader: `${prefix}-signature`, entries: { separator: ' ', valueSeparator: ',' }, id: { header: `${prefix}-id`, signed: true }, timestamp: { header: `${prefix}-timestamp` }, encoding: Base64, loadKey: (secret: Secret | Mac.Key | Ed25519Key) => loadStandardKey(secret) });

    static readonly standard = HeaderScheme.standardWithPrefix('webhook');

    static readonly standardAsymmetric = (endpointId: string) => {
        const id = Result.getOrThrow(
            Result.liftPredicate(
                endpointId,
                (text) => /^[^.]+$/v.test(text),
                () => new Cause.IllegalArgumentError('endpointId must not be empty or contain "."'),
            ),
        );
        return new HeaderScheme({
            ...HeaderScheme.standard,
            content: { prefix: id },
            loadKey: Effect.fnUntraced(function* (secret: Secret | Ed25519Key) {
                const standardKey = Redacted.isRedacted(secret) ? yield* decodeStandardKey(Redacted.value(secret)) : secret;
                const [digest, signer] = yield* Effect.all([Digest.Digest, Signature.Signature]);
                const ed25519 = Mac.isKey(standardKey) ? yield* SigningKey.invalidKeyError(`expected ${KEY_PREFIXES.private} private or ${KEY_PREFIXES.public} public key, received shared secret`) : standardKey;
                const publicKey = Signature.isPrivateKey(ed25519) ? yield* signer.publicKeyOf(ed25519) : ed25519;
                const signingKey = yield* SigningKey.ed25519('v2a', ed25519, (content) => digest.digest(Digest.sha256, content));
                return yield* signingKey.withEndpointKey(Effect.map(Signature.toBytes(publicKey), (bytes) => Bytes.concat([bytes, encoder.encode(`.${id}`)])));
            }),
        });
    };

    static readonly hmac = (signatureHeader: string, { algorithm = Mac.hmacSha256, label = '', separator = ',', encoding = Hex, ...parts }: SignatureOptions & { readonly algorithm?: Mac.Algorithm | undefined } = {}) =>
        new HeaderScheme({ ...parts, signatureHeader, entries: label === '' ? undefined : { separator, valueSeparator: '=' }, encoding, loadKey: (secret: Secret | Mac.Key) => Effect.flatMap(SigningKey.macKey(algorithm, secret), (key) => SigningKey.mac(label, key)) });

    static readonly ed25519 = (signatureHeader: string, { label = '', encoding = Hex, ...options }: SignatureOptions = {}) =>
        new HeaderScheme({
            ...HeaderScheme.hmac(signatureHeader, { ...options, label, encoding }),
            loadKey: (secret: Secret | Ed25519Key) => Effect.flatMap(Redacted.isRedacted(secret) ? Effect.flatMap(decodeWith(encoding, Redacted.value(secret)), (bytes) => Signature.publicKey(Signature.ed25519, bytes)) : Effect.succeed(secret), (key) => SigningKey.ed25519(label, key)),
        });

    static readonly token = (signatureHeader: string, { label = '', ...parts }: Pick<Layout, 'id' | 'queryParam'> & { readonly label?: string | undefined } = {}) =>
        new HeaderScheme({ ...parts, signatureHeader, entries: label === '' ? undefined : { valueSeparator: ' ' }, encoding: textEncoding, loadKey: (secret: Secret) => loadToken(label, secret) });

    static readonly bearer = HeaderScheme.token('authorization', { label: 'Bearer', queryParam: 'access_token' });

    static readonly firstOf = <Key, Services>(...choices: Array.NonEmptyReadonlyArray<{ readonly scheme: HeaderScheme<Key, Services>; readonly accepts?: ((secret: Key) => boolean) | undefined }>): SignatureScheme<Key, Services> => {
        const loadEach = <A>(secrets: Array.NonEmptyReadonlyArray<Key>, load: (scheme: HeaderScheme<Key, Services>, accepted: Array.NonEmptyReadonlyArray<Key>) => Effect.Effect<A, CryptoError.CryptoError, Services>) =>
            Effect.forEach(choices, ({ scheme, accepts = Function.constTrue }) => Array.match(secrets.filter(accepts), { onEmpty: () => Effect.succeed([]), onNonEmpty: (accepted) => Effect.map(load(scheme, accepted), (operations) => [{ ...operations, signatureHeader: scheme.signatureHeader }]) })).pipe(
                Effect.map(Array.flatten),
                Effect.filterOrFail(Array.isArrayNonEmpty, () => SigningKey.invalidKeyError('no scheme takes any of the secrets')),
            );
        return {
            loadSigner: (secrets) =>
                Effect.map(
                    loadEach(secrets, (scheme, accepted) => scheme.loadSigner(accepted)),
                    (signers) => ({
                        sign: (request, options) =>
                            Effect.reduce(
                                signers,
                                () => request,
                                (signed, { sign }) => sign(signed, options),
                            ),
                        verifyChallenge: signers.map(({ verifyChallenge }) => verifyChallenge).find(Predicate.isNotUndefined),
                    }),
                ),
            loadVerifier: (secrets) =>
                Effect.map(
                    loadEach(secrets, (scheme, accepted) => scheme.loadVerifier(accepted)),
                    (verifiers) => ({ verify: (request, options) => (verifiers.find(({ signatureHeader }) => request.headers[signatureHeader] !== undefined) ?? verifiers[0]).verify(request, options), answerChallenge: verifiers.map(({ answerChallenge }) => answerChallenge).find(Predicate.isNotUndefined) }),
                ),
        };
    };

    // --- [KEYS]

    static readonly generateSecret = Effect.fn('HeaderScheme.generateSecret')(function* () {
        const random = yield* SecureRandom.SecureRandom;
        return Redacted.make(`${KEY_PREFIXES.shared}${Base64.encode(yield* random.randomBytes(32))}`);
    });

    static readonly generateKeyPair = Effect.fn('HeaderScheme.generateKeyPair')(function* () {
        const { privateKey, publicKey } = yield* Signature.Signature.use((signer) => signer.generateKeyPair(Signature.ed25519));
        const [seed, point] = yield* Effect.all([Signature.toBytes(privateKey), Signature.toBytes(publicKey)]);
        return { privateKey: Redacted.make(`${KEY_PREFIXES.private}${Base64.encode(seed)}`), publicKey: `${KEY_PREFIXES.public}${Base64.encode(point)}` };
    });

    // --- [SIGNING]

    static readonly EpochSeconds = Schema.Natural.pipe(Schema.decodeTo(Schema.DateTimeUtcFromMillis, SchemaTransformation.transform({ decode: (seconds) => seconds * 1000, encode: (millis) => Math.floor(millis / 1000) })));

    loadSigner(secrets: Array.NonEmptyReadonlyArray<K | SigningKey>) {
        return Effect.gen({ self: this }, function* () {
            const keys = yield* Effect.forEach(secrets, (secret) => Effect.flatMap(this.#load(secret), ({ sign, ...key }) => (sign === undefined ? SigningKey.invalidKeyError('expected shared secret or private key, received public key') : Effect.succeed({ ...key, sign }))));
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
                        const keySignatures = signatures.filter(({ label }) => label === undefined || label === key.label.toLowerCase());
                        return Option.isSome(yield* Effect.findFirst(keySignatures, ({ bytes }) => matches(bytes)));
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
        const entryTexts = entries.map(({ label, value }) => (valueSeparator === undefined ? value : `${label}${valueSeparator}${value}`));
        return separator === undefined ? (entryTexts[0] ?? '') : entryTexts.join(separator);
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

    #read(headers: Headers.Headers, header: string, body: Uint8Array): Result.Result<ReceivedSignature, HttpError> {
        return Result.gen(this, function* () {
            const entries = this.#entries(header);
            const requireText = (subject: string, text: string | undefined) =>
                Result.liftPredicate(
                    text,
                    (value): value is string => value !== undefined && value !== '',
                    () => HttpError.of({ _tag: 'Unsigned' }, subject),
                );
            const nonce = yield* this.id?.signed === true ? requireText(this.id.header, headers[this.id.header]) : Result.succeed(undefined);
            const stamp = yield* Result.transposeMapOption(Option.fromUndefinedOr(this.timestamp), (field) => {
                const [subject, text] = 'header' in field ? [field.header, headers[field.header]] : [this.signatureHeader, entries.findLast(({ label }) => label === field.entry.toLowerCase())?.value];
                return Result.flatMap(requireText(subject, text), (seconds) => Result.mapBoth(decodeEpochSeconds(seconds), { onSuccess: (time) => ({ text: seconds, time }), onFailure: () => HttpError.of({ _tag: 'Unsigned' }, subject) }));
            });
            const signatures = Array.filterMap(entries, ({ label, value }) => (value === '' ? Result.failVoid : Result.mapBoth(this.encoding.decode(value), { onSuccess: (bytes) => ({ label, bytes }), onFailure: Function.constVoid })));
            const content = this.#signedContent(nonce ?? '', Option.match(stamp, { onNone: () => '', onSome: ({ text }) => text }), body);
            return { nonce, issued: Option.map(stamp, ({ time }) => time), content, signatures, credentialInUrl: false };
        });
    }

    #readUrl(request: HttpServerRequest.HttpServerRequest, body: Uint8Array): Result.Result<ReceivedSignature, HttpError> {
        return HttpServerRequest.toURL(request).pipe(
            Option.flatMapNullishOr(({ searchParams }) => (this.queryParam === undefined ? null : searchParams.get(this.queryParam))),
            Option.filter(String.isNonEmpty),
            Option.map((credential) => ({ nonce: undefined, issued: Option.none(), content: body, signatures: [{ label: undefined, bytes: encoder.encode(credential) }], credentialInUrl: true })),
            Result.fromOption(() => HttpError.of({ _tag: 'Unsigned' }, this.signatureHeader)),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEpochSeconds = Schema.decodeResult(Schema.FiniteFromString.pipe(Schema.decodeTo(HeaderScheme.EpochSeconds)));

const decodeWith = (encoding: ByteEncoding, text: string) => Effect.mapError(Effect.fromResult(encoding.decode(text)), (cause) => SigningKey.invalidKeyError('key text is malformed', cause));

const decodeStandardKey = (text: string): Effect.Effect<Mac.Key | Ed25519Key, CryptoError.CryptoError> => {
    const [kind, prefix] = Option.getOrElse(
        Record.findFirst(KEY_PREFIXES, (candidate) => text.startsWith(candidate)),
        () => ['shared', ''] as const,
    );
    return Effect.flatMap(decodeWith(Base64, text.slice(prefix.length)), (bytes): Effect.Effect<Mac.Key | Ed25519Key, CryptoError.CryptoError> =>
        ({ shared: () => Mac.key(Mac.hmacSha256, bytes), private: () => Signature.privateKey(Signature.ed25519, bytes), public: () => Signature.publicKey(Signature.ed25519, bytes) })[kind](),
    );
};

const loadStandardKey = Effect.fnUntraced(function* (secret: Secret | Mac.Key | Ed25519Key) {
    const standardKey = Redacted.isRedacted(secret) ? yield* decodeStandardKey(Redacted.value(secret)) : secret;
    return yield* Mac.isKey(standardKey)
        ? SigningKey.macKey(Mac.hmacSha256, standardKey).pipe(
              Effect.flatMap((macKey) => SigningKey.mac('v1', macKey)),
              Effect.flatMap((signingKey) => signingKey.withEndpointKey(Mac.toBytes(standardKey))),
          )
        : SigningKey.ed25519('v1a', standardKey);
});

const loadToken = (label: string, secret: Secret): Effect.Effect<SigningKey, CryptoError.CryptoError> => {
    const bytes = encoder.encode(Redacted.value(secret));
    return bytes.length === 0 ? SigningKey.invalidKeyError('token must not be empty') : Effect.succeed(SigningKey.symmetric(label, () => Effect.succeed(bytes)));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { HeaderScheme };
